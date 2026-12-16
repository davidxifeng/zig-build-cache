"""Black-box tests. Only disposable caches and repositories are modified."""
from concurrent.futures import ThreadPoolExecutor
import fcntl
import hashlib
import json
import os
import re
import resource
import shutil
import struct
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest

BIN = Path(os.environ.get("ZCACHE_BIN", "zig-out/bin/zig-cache")).resolve()
SHIM = Path(__file__).resolve().parents[1] / "scripts" / "zig-cache-shim"
DAY = 86400


def age(path, seconds):
    t = time.time() - seconds
    os.utime(path, (t, t))


def expire_receipts(local, seconds=7300):
    # Simulate a second sweep after the full grace period. Payload timestamps,
    # manifest identities and the project idle clock stay untouched.
    path = local / ".zig-cache-reclaim-v1"
    checksum, data = path.read_bytes().split(b"\n", 1)
    assert checksum == hashlib.sha256(data).hexdigest().encode()
    stamp = str(int(time.time()) - seconds).encode()
    body = b"".join(row.rsplit(b" ", 1)[0] + b" " + stamp + b"\n" for row in data.splitlines())
    path.write_bytes(hashlib.sha256(body).hexdigest().encode() + b"\n" + body)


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

    def shim_environment(self, compiler):
        tools = self.base / "user's $(touch INJECTED) tools"
        tools.mkdir()
        (tools / "zig-cache").symlink_to(BIN)
        (tools / "zig").symlink_to(compiler)
        directory = self.base / ".local/bin"
        self.env["PATH"] = f"{directory}:{tools}:{self.env['PATH']}"
        return directory / "zig", tools

    def run_command(self, *args, cwd=None, status=0, **options):
        if args[0] == SHIM:
            options["HOME"] = str(self.base)
        result = subprocess.run(args, cwd=cwd or self.base, text=True, capture_output=True,
                                env={**self.env, **options}, timeout=180)
        self.assertEqual(status, result.returncode, (args, result.stdout, result.stderr))
        return result.stdout + result.stderr

    def test_path_shim_forwards_arguments_and_uninstalls(self):
        shim, tools = self.shim_environment(self.stub)
        self.stub.write_text("""#!/bin/sh
if [ "$1" = version ]; then echo 0.17.1; exit 0; fi
printf '<%s>\\n' "$ZIG_LOCAL_CACHE_DIR" "$@"
exit "${STATUS:-0}"
""")
        self.assertIn("Active:", self.run_command(SHIM, "install"))
        inode = shim.stat().st_ino
        self.run_command(SHIM, "install")
        self.assertEqual(inode, shim.stat().st_ino)
        self.assertIn("Active:", self.run_command(SHIM, "status"))
        self.assertIn("Inactive", self.run_command(SHIM, "status", status=1,
                                                    PATH=f"{tools}:{self.env['PATH']}"))
        self.assertEqual(self.run_command("zig", "init"), "<>\n<init>\n")
        self.assertEqual(self.run_command("zig", "build", "--cache-dir", "x"),
                         "<>\n<build>\n<--cache-dir>\n<x>\n")
        self.assertEqual(self.run_command("zig", "test", ZIG_LOCAL_CACHE_DIR="manual"),
                         "<manual>\n<test>\n")
        self.assertFalse(self.store.exists())
        out = self.run_command("zig", "build", "run", "--", "a b", "", "*", "--cache-dir")
        self.assertIn(f"<{self.store}/", out)
        self.assertIn("<build>\n<run>\n<-->\n<a b>\n<>\n<*>\n<--cache-dir>\n", out)
        self.run_command("zig", "build", STATUS="37", status=37)
        self.assertIn("real Zig compiler", self.run_command("zig", "version", ZCACHE_ZIG=str(shim), status=1))
        self.assertIn("real Zig compiler", self.run_command("zig", "version", ZCACHE_ZIG=str(BIN), status=1))
        other = self.base / "other zig"
        other.write_text("#!/bin/sh\necho 0.16.0\n")
        other.chmod(0o700)
        self.assertEqual(self.run_command("zig", "version", ZCACHE_ZIG=str(other)), "0.16.0\n")
        self.assertFalse((self.base / "INJECTED").exists())
        self.run_command(SHIM, "uninstall")
        self.assertFalse(shim.exists())
        self.assertEqual(self.run_command("zig", "build"), "<>\n<build>\n")
        self.assertTrue(self.store.exists())

    def test_path_shim_leaves_existing_executables_and_links_untouched(self):
        _, tools = self.shim_environment(self.stub)
        directory = self.base / "custom bin"
        directory.mkdir()
        target = directory / "zig"
        args = ("--dir", directory)
        for source in (None, self.stub, self.base / "missing"):
            if source:
                target.symlink_to(source)
            else:
                target.write_text("mine")
            for action in ("install", "uninstall"):
                self.assertIn("Refusing", self.run_command(SHIM, action, *args, status=1))
                if source:
                    self.assertEqual(target.readlink(), source)
                else:
                    self.assertEqual(target.read_text(), "mine")
            target.unlink()
        self.assertIn("Inactive", self.run_command(SHIM, "install", *args, status=1))
        self.assertIn("Active:", self.run_command(SHIM, "status", *args, PATH=f"{directory}:{tools}:/usr/bin:/bin"))
        self.run_command(SHIM, "uninstall", *args)

    def test_path_shim_real_projects_without_shell_setup(self):
        # The developer's own PATH may already contain a shim.
        compiler = re.search(r'\.zig_exe = "([^"]+)"', self.run_command("zig", "env"))[1]
        self.shim_environment(compiler)
        self.run_command(SHIM, "install")
        self.assertIn(f'.zig_exe = "{compiler}"', self.run_command("zig", "env"))
        for name in ("alpha", "beta"):
            project = self.base / name
            project.mkdir()
            self.run_command("zig", "init", cwd=project)
            self.run_command("zig", "build", cwd=project)
            out = self.run_command("zig", "build", "--summary", "all", cwd=project)
            self.assertRegex(out, rf"compile exe {name} .*cached")
            self.assertTrue((project / "zig-out/bin" / name).is_file())
            self.assertFalse((project / ".zig-cache").exists())
            local, = self.store.glob(f"{name}-*/local")
            self.assertIn(str(local), self.run_command("zig-cache", "doctor", cwd=project))
        self.assertIn("Managed caches: 2", self.run_command("zig-cache", "stats"))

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
        # A size limit cannot authorize deleting an opaque cache.
        self.assertTrue((cold / "data").exists())

    def test_cache_boundaries_prevent_managed_eviction_of_global_packages(self):
        local = self.register("project")
        global_root = local / "global"
        package = global_root / "p" / "download"
        package.parent.mkdir(parents=True)
        package.write_bytes(b"preserve")
        age(local.parent, 8 * DAY)
        alias = self.base / "via-link"
        alias.symlink_to(global_root)
        for path in [global_root, alias, alias / "missing", global_root.relative_to(self.base),
                     self.store.parent, self.store]:
            env = {"ZIG_GLOBAL_CACHE_DIR": str(path)}
            for args in [("gc", "--apply"), ("gc", "--explain"), ("global", "gc", "--apply"),
                         ("global", "gc", "--objects", "--apply"), ("doctor",), ("build",)]:
                output = self.cli(*args, status=1, **env)
                self.assertIn("must be separate", output)
            self.assertEqual(package.read_bytes(), b"preserve")
        self.assertFalse((global_root / "missing").exists())
        self.assertIn("Managed caches: 1", self.cli("stats", ZIG_GLOBAL_CACHE_DIR=str(alias)))

    def use_default_layout(self):
        for key in ("ZCACHE_HOME", "ZIG_GLOBAL_CACHE_DIR", "XDG_CACHE_HOME"):
            self.env.pop(key, None)
        home = self.base / "home"
        home.mkdir()
        self.env["HOME"] = str(home)
        root = home / ".cache" / "zig"
        self.store = root / "projects" / "v1"
        return root

    def test_default_layout_real_compiler_and_old_caches_untouched(self):
        root = self.use_default_layout()
        repo = self.base / "example-project"
        repo.mkdir()
        report = self.cli("doctor", cwd=repo, real=True)
        self.assertIn(f"Managed root: {self.store}\n", report)
        self.assertIn(f"Global cache (manual global gc only): {root / 'global'}\n", report)
        self.assertFalse(root.exists())
        legacy = [root.parent / "zig-managed/v1/old", root / "o/old"]
        for p in legacy:
            p.parent.mkdir(parents=True)
            p.write_bytes(b"keep")
        compiler_env = self.cli("zig", "env", real=True)
        reported = re.search(r'\.global_cache_dir = "([^"]+)"', compiler_env)[1]
        self.assertEqual((self.base / reported).resolve(), root / "global")
        self.assertIn(f'.ZIG_GLOBAL_CACHE_DIR = "{root / "global"}"', compiler_env)
        (repo / "probe.zig").write_text("export fn probe() u32 { return 42; }\n")
        self.cli("build-obj", "probe.zig", cwd=repo, real=True)
        local, = self.store.glob("*/local")
        self.assertRegex(local.parent.name, r"^example-project-[0-9a-f]{32}$")
        self.assertIn(str(local), report)
        self.assertTrue((local / "h").is_dir())
        self.assertTrue((root / "global/b").is_dir())
        self.assertFalse((repo / ".zig-cache").exists())
        other = self.base / "other" / repo.name
        other.mkdir(parents=True)
        second = Path(self.cli("build", cwd=other).strip())
        self.assertNotEqual(local, second)
        self.assertEqual(self.store, second.parent.parent)
        self.assertIn("Managed caches: 2", self.cli("stats", "--global"))
        age(local.parent, 8 * DAY)
        self.cli("gc", "--apply")
        self.assertFalse(local.exists())
        self.assertTrue(second.exists() and (root / "global/b").is_dir())
        self.assertEqual([b"keep", b"keep"], [p.read_bytes() for p in legacy])

    def test_layout_respects_xdg_and_independent_overrides(self):
        self.use_default_layout()
        xdg = self.base / "xdg"
        self.env["XDG_CACHE_HOME"] = str(xdg)
        global_path = xdg / "zig/global"
        project_path = xdg / "zig/projects/v1"
        report = self.cli("doctor")
        self.assertIn(str(global_path), report)
        self.assertIn(str(project_path), report)
        custom = self.base / "custom"
        report = self.cli("doctor", ZCACHE_HOME=str(custom))
        self.assertIn(str(custom / "v1"), report)
        self.assertIn(str(global_path), report)
        report = self.cli("doctor", ZIG_GLOBAL_CACHE_DIR=str(custom))
        self.assertIn(str(project_path), report)
        self.assertIn(str(custom), report)
        self.assertFalse(custom.exists() or xdg.exists())

    def test_default_global_and_project_collection_are_disjoint(self):
        root = self.use_default_layout()
        global_dir, put, _ = self.global_fixture(root / "global")
        local = self.register("project")
        data = local / "z" / ("a" * 32)
        data.parent.mkdir()
        target = put("z/" + data.name)
        data.write_bytes(target.read_bytes())
        age(data, 40 * DAY)
        self.assertIn("Removed: 1 ZIR", self.cli("global", "gc", "--apply"))
        self.assertFalse(target.exists())
        self.assertTrue(data.exists())
        self.assertIn("must be separate", self.cli("gc", "--apply", status=1, ZIG_GLOBAL_CACHE_DIR=str(root)))
        self.assertTrue(data.exists())
        self.assertNotIn(str(local), self.cli("global"))
        self.assertTrue((global_dir / "p").is_dir())

    def test_misnamed_project_is_not_collected(self):
        local = self.register("测试 project")
        self.assertTrue(local.parent.name.startswith("测试_project-"))
        renamed = local.parent.rename(self.store / ("other-" + local.parent.name[-32:]))
        age(renamed, 8 * DAY)
        out = self.cli("gc", "--explain", "--apply")
        self.assertIn("directory name does not match owner", out)
        self.assertTrue((renamed / "local").exists())

    def test_uncreated_and_overridden_global_cache_boundaries(self):
        alias = self.base / "alias"
        self.store.parent.mkdir()
        alias.symlink_to(self.store.parent)
        nested = alias / "v1" / "global"
        ambiguous = self.base / "missing" / ".." / "alias" / "v1" / "global"
        self.cli("build", "--global-cache-dir", str(ambiguous), status=1)
        for options in [["--global-cache-dir", str(nested)], [f"--global-cache-dir={nested}"]]:
            self.assertIn("must be separate", self.cli("build", *options, status=1))
        self.cli("build", ZCACHE_HOME=str(alias / "cache"),
                 ZIG_GLOBAL_CACHE_DIR=str(self.store.parent), status=1)
        self.assertFalse(self.store.exists())
        self.assertFalse((alias / "cache").exists())
        sibling = self.store.parent / "v1-global"
        self.assertIn(str(self.store), self.cli("build", "--global-cache-dir", str(sibling)))
        self.assertIn(str(self.store), self.cli("build", "run", "--", "--global-cache-dir", str(nested)))
        self.assertFalse(nested.exists())

    def test_preserve_native_build_and_diagnose_project_without_writes(self):
        repo, native = self.existing()
        child = repo / "src"
        child.mkdir()
        self.assertIn("can duplicate", self.cli("doctor", child))
        self.env["ZCACHE_EXISTING"] = "preserve"
        doctor = self.cli("doctor", child)
        self.assertIn(f"Project: {repo}\n", doctor)
        self.assertIn(f"Native cache: {native}", doctor)
        self.assertIn("Build route: native", doctor)
        self.assertIn("bypassed", self.cli("doctor", repo, ZIG_LOCAL_CACHE_DIR="custom"))
        self.assertEqual(self.cli("build", cwd=child), "\n")
        self.assertEqual(self.cli("test", "a.zig", cwd=child), "\n")
        self.assertEqual(self.cli("run", "a.zig", cwd=child), "\n")
        self.assertEqual(self.cli("zig", "build", "--build-file", repo / "build.zig"), "\n")
        self.cli("build", cwd=repo, STATUS="41", status=41)
        self.assertIn("adopt", self.cli("trace", cwd=repo, status=1))
        self.assertIn("ZCACHE_EXISTING", self.cli("build", cwd=repo, ZCACHE_EXISTING="bad", status=1))
        self.assertFalse(self.store.exists())
        self.cli("adopt", repo, "--apply")
        managed = next(self.store.glob("*/local"))
        stamp = managed.parent.stat().st_mtime_ns
        self.assertIn("Build route: managed", self.cli("doctor", repo))
        self.assertEqual(managed.parent.stat().st_mtime_ns, stamp)
        native.mkdir()
        (native / "another").write_text("IDE")
        self.assertIn("Both cache directories", self.cli("doctor", repo))
        self.assertEqual(self.cli("build", cwd=repo).strip(), str(managed))
        fd = os.open(managed.parent, os.O_RDONLY)
        try:
            fcntl.flock(fd, fcntl.LOCK_SH)
            self.assertIn("Managed cache busy", self.cli("doctor", repo))
        finally:
            os.close(fd)
        age(managed.parent, 8 * DAY)
        self.cli("gc", "--apply")
        self.assertEqual(self.cli("build", cwd=repo), "\n")
        self.assertFalse(managed.exists())
        self.assertEqual((native / "another").read_text(), "IDE")

    def test_preserve_ignores_empty_native_tree_and_respects_overrides(self):
        self.env["ZCACHE_EXISTING"] = "preserve"
        (self.base / "build.zig").touch()
        cache = self.base / ".zig-cache"
        (cache / "tmp").mkdir(parents=True)
        (cache / "empty").touch()
        self.assertIn("Build route: managed", self.cli("doctor"))
        self.assertIn(str(self.store), self.cli("build"))
        repo, native = self.existing()
        self.assertIn(str(self.store), self.cli("build", cwd=repo, ZCACHE_EXISTING="managed"))
        self.assertTrue(native.exists())
        self.assertEqual(self.cli("build", "--cache-dir", "elsewhere", cwd=repo), "\n")
        other = self.base / "linked"
        other.mkdir()
        (other / "build.zig").touch()
        (other / ".zig-cache").symlink_to(native)
        self.assertIn("symbolic link", self.cli("build", cwd=other, status=1))
        self.assertTrue((other / ".zig-cache").is_symlink())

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

    def add_generations(self, local, sizes, age_seconds=0):
        """A complete no-input task and its replacements, newest first."""
        task = "a" * 32
        manifest = local / "h" / task
        manifest.parent.mkdir()
        manifest.write_bytes(b"\0")
        text = subprocess.check_output(["zig", "cache-cat", manifest], text=True)
        current = re.search(r'\.discovered_hash = "(\w{32})"', text)[1]
        paths, rows = [], []
        replaced = int(time.time()) - age_seconds
        for i, size in enumerate(sizes):
            key = current if i == 0 else f"{i:032x}"
            obj = local / "o" / key
            obj.mkdir(parents=True)
            with (obj / "payload").open("wb") as f:
                f.truncate(size)
            paths.append(obj)
            rows.append(f"{task} {key} {replaced if i else 0}\n")
        data = "".join(rows).encode()
        (local / ".zig-cache-history-v1").write_bytes(hashlib.sha256(data).hexdigest().encode() + b"\n" + data)
        return paths

    def test_repair_only_fully_vanished_tasks_after_a_cache_reset(self):
        self.env.update(ZCACHE_AUTO_GC="off", ZCACHE_MAX_MIB="1")
        local = self.register("reset")
        current, = self.add_generations(local, [1100000])
        history = local / ".zig-cache-history-v1"
        task, old, older = ("b" * 32, "c" * 32, "d" * 32)
        data = history.read_bytes().split(b"\n", 1)[1]
        data += f"{task} {old} 0\n{task} {older} 1\n".encode()
        saved = hashlib.sha256(data).hexdigest().encode() + b"\n" + data
        history.write_bytes(saved)

        def sweep():
            self.cli("build", cwd=self.base / "reset", ZCACHE_AUTO_GC="always")
            return json.loads((self.store / ".last-gc").read_text().splitlines()[-1])["metrics"]

        for key in (task, old, older):
            obj = local / "o" / key
            obj.mkdir()
            self.assertEqual(sweep()["missing_manifests"], 1)
            self.assertEqual(history.read_bytes(), saved)
            obj.rmdir()
        # A trace or an unfinished manifest also preserves all versions.
        trace = local / ".zig-cache-usage-v1"
        report = f"{int(time.time())} {'f'*32} 1 {older}\n".encode()
        trace.write_bytes(hashlib.sha256(report).hexdigest().encode() + b"\n" + report)
        self.assertIn("MissingManifest", self.cli("gc", "--apply"))
        trace.unlink()
        pending = local / "h" / task
        pending.touch()
        self.assertNotIn("Repaired", self.cli("gc", "--apply", "--explain"))
        pending.unlink()
        self.assertIn("Would repair history for 1 vanished task", self.cli("gc", "--explain"))
        self.assertIn("1 vanished task can be repaired", self.cli("stats"))
        self.assertEqual(history.read_bytes(), saved)
        metrics = sweep()
        self.assertEqual(metrics["repaired_tasks"], 1)
        self.assertEqual(metrics["invalid_metadata"], 0)
        self.assertNotIn(task, history.read_text())
        self.assertTrue(current.exists())
        self.assertEqual(sweep()["repaired_tasks"], 0)
        self.assertNotIn("Skipped object analysis", self.cli("gc", "--explain"))

    def test_gc_can_seed_settled_tasks_without_any_recorded_history(self):
        local = self.register("first")
        current, = self.add_generations(local, [1100000])
        history = local / ".zig-cache-history-v1"
        history.unlink()
        self.env["ZCACHE_MAX_MIB"] = "1"
        self.assertIn("1 settled task will sync", self.cli("stats"))
        self.assertIn("Would sync history for 1 settled task", self.cli("gc", "--explain"))
        self.assertFalse(history.exists())
        self.assertIn("Synced history for 1 settled task", self.cli("gc", "--apply", "--explain"))
        self.assertIn(f"{'a' * 32} {current.name} 0", history.read_text())
        self.assertNotIn("Would sync", self.cli("gc", "--explain"))
        self.assertTrue(current.exists())

    def test_expired_temp_requires_pressure_gone_parent_and_one_hour_idle(self):
        self.env["ZCACHE_AUTO_GC"] = "off"
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            repo = root / "workspace"
            repo.mkdir()
            local = Path(self.cli("build", cwd=repo).strip())
            (local / "large").write_bytes(bytes(1100000))
            opts = dict(ZCACHE_MAX_MIB="1")
            age(local.parent, 3700)
            self.cli("gc", "--apply", **opts)
            repo.rmdir()
            self.cli("gc", "--apply", **opts)
            self.assertTrue(local.is_dir(), "a missing subproject is insufficient")
        age(local.parent, 3500)
        self.cli("gc", "--apply", **opts)
        age(local.parent, 3700)
        self.cli("gc", "--apply")
        self.assertTrue(local.is_dir())
        trace = local / ".zig-cache-usage-v1"
        sample = f"{int(time.time())} {'a'*32} 1 {'b'*32}\n".encode()
        trace.write_bytes(hashlib.sha256(sample).hexdigest().encode() + b"\n" + sample)
        self.assertIn("traced within 24h", self.cli("gc", "--apply", "--explain", **opts))
        trace.unlink()
        fd = os.open(local.parent, os.O_RDONLY)
        try:
            fcntl.flock(fd, fcntl.LOCK_SH)
            self.cli("gc", "--apply", **opts)
        finally:
            os.close(fd)
        self.assertIn("vanished temporary project", self.cli("gc", "--explain", **opts))
        self.assertTrue(local.is_dir())
        self.cli("build", ZCACHE_AUTO_GC="always", **opts)
        record = json.loads((self.store / ".last-gc").read_text().splitlines()[-1])
        self.assertEqual(record["metrics"]["expired_temp_projects"], 1)
        self.assertEqual(record["metrics"]["no_objects"], 1)
        self.assertEqual(record["metrics"]["unsupported_projects"], 0)
        self.assertFalse(local.exists())
        self.assertTrue((local.parent / "owner").is_file())
        self.assertFalse(root.exists())

    def test_two_hour_replacement_grace_and_preserve_missing_normal_project(self):
        local = self.register("permanent")
        current, previous = self.add_generations(local, [1100000, 50000], age_seconds=7100)
        self.cli("gc", "--apply")
        self.assertTrue(previous.exists())
        history = local / ".zig-cache-history-v1"
        body = history.read_bytes().split(b"\n", 1)[1]
        body = re.sub(rb" [0-9]{10}\n", f" {int(time.time()) - 7250}\n".encode(), body)
        history.write_bytes(hashlib.sha256(body).hexdigest().encode() + b"\n" + body)
        self.assertIn("superseded for 2h", self.cli("gc", "--apply", "--explain"))
        self.assertFalse(previous.exists())
        (self.base / "permanent").rmdir()
        age(local.parent, 5 * 3600)
        self.cli("gc", "--apply", ZCACHE_MAX_MIB="1")
        self.assertTrue(current.exists())

    def test_automatic_budget_pressure_respects_lru_and_cooldown(self):
        oldest, newer, recent = [self.register(n) for n in ("old", "new", "recent")]
        current, previous = self.add_generations(oldest, [100000, 350000])
        newer_pair = self.add_generations(newer, [100000, 350000])
        (recent / "data").write_bytes(b"x" * 450000)
        age(oldest.parent, 120)
        age(newer.parent, 60)
        self.env["ZCACHE_MAX_MIB"] = "1"
        self.register("recent")
        self.assertTrue(previous.exists(), "pressure check should be throttled")
        self.assertIn("Over budget by", self.cli("stats"))
        age(self.store / ".last-gc", 600)
        self.cli("build", cwd=self.base / "recent", STATUS="23", status=23)
        self.assertTrue(previous.exists())
        self.register("recent")
        self.assertFalse(previous.exists())
        self.assertTrue(current.exists() and all(p.exists() for p in newer_pair) and recent.exists())
        self.assertNotIn("Over budget by", self.cli("stats"))

    def test_busy_estimate_never_drives_eviction(self):
        local = self.register("compiling")
        other = self.register("other")
        _, previous = self.add_generations(other, [100000, 200000])
        with (local / "payload").open("wb") as f:
            f.truncate(2 * 1024**2)
        self.env["ZCACHE_MAX_MIB"] = "1"
        fd = os.open(local.parent, os.O_RDONLY)
        try:
            fcntl.flock(fd, fcntl.LOCK_SH)
            stats = self.cli("stats")
            self.assertIn(f"Busy (estimate): 2.0 MiB  {self.base / 'compiling'}", stats)
            self.assertIn("Managed (excluding busy projects): 0.3 MiB", stats)
            self.assertIn("Estimated total including 1 busy project: 2.3 MiB", stats)
            self.cli("gc", "--apply")
            self.assertTrue(previous.exists())
            fcntl.flock(fd, fcntl.LOCK_EX)
            stats = self.cli("stats")
            self.assertIn("Busy (size unavailable)", stats)
            self.assertNotIn("Estimated total", stats)
        finally:
            os.close(fd)

    def test_build_rechecks_budget_after_an_overlapping_probe_or_sweep(self):
        # The nested build finishes while the outer project is still locked.
        # Its inventory excludes the only project that exceeds the budget.
        self.stub.write_text("""#!/bin/sh
if [ "$1" = version ]; then echo 0.17.1; exit 0; fi
if [ "$NESTED" = 1 ]; then
    (cd "$OTHER" && NESTED=0 "$WRAPPER" build > /dev/null) || exit 10
fi
echo "$ZIG_LOCAL_CACHE_DIR"
""")
        self.env.update(ZCACHE_MAX_MIB="1", WRAPPER=str(BIN), OTHER=str(self.base / "other"))
        self.register("other")
        for seconds in (600, 3700):
            with self.subTest(seconds=seconds):
                name = f"outer-{seconds}"
                local = self.register(name)
                current, old = self.add_generations(local, [1000, 1100000])
                sweep = self.store / ".last-gc"
                age(sweep, seconds)
                self.cli("build", cwd=self.base / name, NESTED="1")
                self.assertTrue(current.exists())
                self.assertFalse(old.exists())
                rows = [json.loads(line) for line in sweep.read_text().splitlines()]
                self.assertEqual(rows[-1]["removed_bytes"], 1100000)
                if seconds == 600:
                    self.assertTrue((self.store / ".last-budget-check").exists())
                else:
                    self.assertEqual(rows[-2]["busy_projects"], 1)
                before = sweep.stat().st_mtime_ns
                self.register(name)
                self.assertEqual(before, sweep.stat().st_mtime_ns)

    def test_active_budget_preserves_current_and_stops_when_satisfied(self):
        local = self.register("example")
        current, previous, older = self.add_generations(local, [600000, 300000, 300000])
        small = dict(ZCACHE_MAX_MIB="1")
        self.assertIn("Generations: 1 per input", self.cli("doctor"))
        # Equal timestamps still prefer the oldest generation. Removing it
        # satisfies the budget, so the new replacement gets its normal grace.
        preview = self.cli("gc", "--explain", **small)
        self.assertIn("Generation 3", preview)
        self.assertIn(f"Keep {previous.name}  replaced less than 2h ago", preview)
        self.assertNotIn("Whole cache", preview)
        self.assertTrue(older.exists())
        self.cli("gc", "--apply", **small)
        self.assertFalse(older.exists())
        self.assertTrue(current.exists() and previous.exists())
        # A 1 MiB excess cannot force a cold build even when the latest
        # generation alone is larger than the store's entire budget.
        with (current / "payload").open("wb") as f:
            f.truncate(2 * 1024**2)
        self.assertNotIn("Would remove", self.cli("gc", ZCACHE_KEEP_GENERATIONS="2", **small))
        self.assertNotIn("Would remove", self.cli("gc"))
        self.assertIn("Generation 2", self.cli("gc", "--apply", "--explain", **small))
        self.assertFalse(previous.exists())
        again = self.cli("gc", "--apply", **small)
        self.assertIn("Over budget by 1.0 MiB", again)
        self.assertIn("Removed: 0.0 MiB", again)
        self.assertTrue(current.exists())

    def test_previous_generation_expires_without_pressure_unless_pinned(self):
        local = self.register("example")
        current, previous = self.add_generations(local, [100, 200], age_seconds=DAY + 1)
        self.assertNotIn("Would remove", self.cli("gc", ZCACHE_KEEP_GENERATIONS="2"))
        self.assertIn("superseded for 2h", self.cli("gc", "--explain", "--apply"))
        self.assertTrue(current.exists())
        self.assertFalse(previous.exists())

    def test_budget_check_cannot_delay_hourly_expiry(self):
        old = self.register("old")
        (old / "data").write_text("old")
        age(old.parent, 8 * DAY)
        sweep = self.store / ".last-gc"
        probe = self.store / ".last-budget-check"
        age(sweep, 3400)
        report = self.cli("stats")
        self.assertIn("Budget check due", report)
        self.assertIn("Last automatic sweep: 0h 56m", report)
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
            last = (self.store / ".last-gc").read_text().splitlines()[-1]
            self.assertEqual(json.loads(last)["busy_projects"], 1)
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

    def test_auto_sweep_history_is_bounded_read_only_and_tolerates_old_stamps(self):
        self.env.update(ZCACHE_AUTO_GC="always", ZCACHE_MAX_MIB="1")
        local = self.register("demo")
        stamp = self.store / ".last-gc"
        stamp.write_bytes(b"")  # pre-0.15 timestamp
        self.assertIn("Last automatic sweep:", self.cli("stats"))
        current, previous = self.add_generations(local, [400000, 800000])
        self.register("demo")
        self.assertTrue(current.exists() and not previous.exists())
        raw = stamp.read_bytes()
        row = json.loads(raw)
        self.assertEqual(row["removed_bytes"], 800000)
        self.assertEqual(row["before_bytes"] - row["after_bytes"], 800000)
        self.assertEqual(row["budget_bytes"], 1024**2)
        self.assertEqual(row["busy_projects"], 0)
        self.assertEqual(row["metrics"]["generation_bytes"], 800000)
        self.assertGreaterEqual(row["metrics"]["elapsed_ms"], 0)
        self.assertIn("Removed 0.8 MiB", self.cli("stats"))
        self.assertIn("generations 0.8", self.cli("stats"))
        self.cli("gc", "--explain")
        self.cli("gc", "--apply")
        self.cli("build", cwd=self.base / "demo", STATUS="23", status=23)
        self.assertEqual(stamp.read_bytes(), raw)
        for _ in range(16):
            self.register("demo")
        rows = [json.loads(line) for line in stamp.read_bytes().splitlines()]
        self.assertEqual(len(rows), 16)
        self.assertTrue(all(r["removed_bytes"] == 0 for r in rows))
        self.assertNotIn("demo", stamp.read_text())
        # Legacy rows remain readable across the metrics upgrade.
        legacy = dict(row)
        del legacy["metrics"]
        stamp.write_text(json.dumps(legacy) + "\n")
        self.assertIn("Removed 0.8 MiB", self.cli("stats"))
        self.register("demo")
        self.assertEqual(2, len(stamp.read_text().splitlines()))
        stamp.write_bytes(b"invalid\n")
        self.assertNotIn("invalid", self.cli("stats"))
        self.register("demo")
        self.assertEqual(json.loads(stamp.read_bytes())["removed_bytes"], 0)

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
        age(local.parent, 7200)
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
        obj = self.scratch_object(cache, seconds=5400)
        fingerprint = (obj.stat().st_ino, obj.read_bytes(), obj.stat().st_mtime_ns)
        self.assertIn("temporary object", self.cli("adopt", cwd=repo))
        self.assertFalse(self.store.exists())
        self.cli("adopt", "--apply", cwd=repo)
        local = next(self.store.glob("*/local"))
        moved = local / obj.relative_to(cache)
        self.assertEqual(fingerprint, (moved.stat().st_ino, moved.read_bytes(), moved.stat().st_mtime_ns))
        self.assertIn("modified within 2h", self.cli("gc", "--explain", "--apply"))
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
        root = self.use_default_layout()
        # Isolate the local cache move. Native Zig otherwise uses a different
        # global cache, which can invalidate the build even before adoption.
        repo = self.base / "warm"
        repo.mkdir()
        # Force the native location even with a user-wide zig shim on PATH.
        native_env = {**self.env, "ZIG_GLOBAL_CACHE_DIR": str(root / "global"),
                      "ZIG_LOCAL_CACHE_DIR": str(repo / ".zig-cache")}
        def zig(*args):
            cmd = subprocess.run(["zig", *args], cwd=repo, env=native_env,
                                 capture_output=True, check=True, text=True, timeout=180)
            return cmd.stdout + cmd.stderr
        zig("init")
        zig("build")
        cache = repo / ".zig-cache"
        self.env["ZCACHE_EXISTING"] = "preserve"
        native_build = self.cli("zig", "build", "--summary", "all", cwd=repo, real=True)
        self.assertRegex(native_build, r"compile exe warm .*cached")
        self.assertFalse(self.store.exists())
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
        self.assertIn(str(xdg / "zig/global"), self.cli("global", XDG_CACHE_HOME=str(xdg)))
        self.assertFalse(xdg.exists())

    def global_fixture(self, root=None):
        if root is None:
            root = self.base / "global cache"
            self.env["ZIG_GLOBAL_CACHE_DIR"] = str(root)
        for sub in ["z", "h", "p", "o", "tmp", "b/" + "0" * 32]:
            (root / sub).mkdir(parents=True)
        (root / "b" / ("0" * 32) / "builtin.zig").write_text(
            'pub const zig_version_string = "0.17.1";\n')
        # Native 64-bit Zig 0.17.1 ZIR header, one extended struct_decl,
        # a reserved string byte and the two reserved extra words.
        header = struct.pack("=4I4Q", 1, 1, 9, 0, 42, 30, 100, 0)
        data = header + struct.pack("=BIHHB9I", 253, 2, 0, 0, 0, *([0] * 9))
        def put(name, payload=data):
            path = root / name
            path.write_bytes(payload)
            age(path, 40 * DAY)
            return path
        return root, put, data

    def test_global_object_inventory_mixed_formats_and_references(self):
        root, put, _ = self.global_fixture()
        key = "5537e3d6c8be8b8c70e584ae1144eed3"
        owner = "56e09161519f86fc6d73c61ef29ce54d.txt"
        put("h/" + owner, b"0\n0 1 2 82547a8dd7f3efb3f077622e34876868 1 input with spaces.c\n")
        put("h/" + "0" * 32, b"\0")
        put("h/" + "1" * 32, b"")
        for k in [key, "1" * 32, "2" * 32]:
            (root / "o" / k).mkdir()
            put(f"o/{k}/test.o", b"fixture")
        (root / "o" / ("f" * 32)).symlink_to(root / "p")
        before = {f: f.lstat().st_mtime_ns for f in root.rglob("*")}
        report = self.cli("global", "objects", "--explain")
        self.assertIn("1 binary, 1 text, 1 unfinished", report)
        self.assertIn(f"paired o/{key}  7 bytes  {owner}", report)
        self.assertIn("referenced o/" + "1" * 32, report)
        self.assertIn("unmatched o/" + "2" * 32, report)
        self.assertNotIn("o/" + "f" * 32, report)
        self.assertEqual(before, {f: f.lstat().st_mtime_ns for f in root.rglob("*")})
        self.assertFalse(self.store.exists())
        put("h/" + "3" * 32 + ".txt", f"0\n1 2 3 {'4'*32} 0 o/{key}/test.o\n".encode())
        self.assertIn(f"referenced o/{key}", self.cli("global", "objects", "--explain"))
        put("h/" + "5" * 32, b"broken")
        self.assertIn("unrecognized global manifest", self.cli("global", "objects", status=1))
        self.cli("global", "objects", "--apply", status=1)

    def paired_fixture(self):
        root, put, _ = self.global_fixture()
        key = "5537e3d6c8be8b8c70e584ae1144eed3"
        owner = put("h/56e09161519f86fc6d73c61ef29ce54d.txt",
                    b"0\n0 1 2 82547a8dd7f3efb3f077622e34876868 1 input.c\n")
        legacy = root / "b" / ("1" * 32)
        legacy.mkdir()
        marker = legacy / "builtin.zig"
        marker.write_text('pub const zig_version_string = "0.17.0-dev.1818+7051f8e73";\n')
        directory = root / "o" / key
        directory.mkdir()
        obj = put(f"o/{key}/input.o", b"\x7fELF\x02\x01\x01" + bytes(9) + b"\x01" + bytes(64))
        age(directory, 40 * DAY)
        return root, owner, marker, obj, put

    def test_descriptor_limits_for_global_gc_and_adoption(self):
        root, owner, marker, obj, put = self.paired_fixture()
        repo, cache = self.existing()
        for i in range(80):
            put(f"h/{i:032x}", b"")
            (cache / "h" / f"{i:032x}").write_bytes(b"\0")
        for i in range(20):
            self.scratch_object(cache, key=f"{i:016x}")
        original = resource.getrlimit(resource.RLIMIT_NOFILE)
        def limited(*args, hard, status):
            def lower():
                resource.setrlimit(resource.RLIMIT_NOFILE, (32, hard))
            result = subprocess.run([BIN, *args], cwd=self.base, text=True, capture_output=True,
                                    env={**self.env, "ZCACHE_ZIG": str(self.stub)},
                                    preexec_fn=lower, timeout=20)
            self.assertEqual(result.returncode, status, result.stderr)
            return result.stdout + result.stderr
        args = ("global", "gc", "--objects")
        before = owner.read_bytes()
        self.assertIn("file limit", limited(*args, "--apply", hard=32, status=1))
        self.assertEqual(owner.read_bytes(), before)
        self.assertTrue(obj.exists())
        self.assertIn("Preview: 1 paired", limited(*args, hard=256, status=0))
        self.assertIn("Would move", limited("adopt", repo, hard=256, status=0))
        self.assertTrue(cache.is_dir())
        self.assertEqual(original, resource.getrlimit(resource.RLIMIT_NOFILE))

    def test_global_gc_byte_target_stops_at_oldest_whole_object(self):
        root, owner, marker, obj, put = self.paired_fixture()
        old_key = "d88bc18ee20f635045e8f001524e9918"
        old_owner = put("h/663108ed2a3cb4721b4763f73ca00727.txt",
                        b"0\n1 2 3 c3b9f85cbff0a01dae7a33aa2affe98c 1 test.c\n")
        (root / "o" / old_key).mkdir()
        old = put(f"o/{old_key}/test.o", obj.read_bytes() + bytes(1024**2))
        for path in [old_owner, old, old.parent]:
            age(path, 50 * DAY)
        args = ("global", "gc", "--objects", "--reclaim-mib", "1", "--explain")
        preview = self.cli(*args)
        self.assertIn("Target: 1 MiB reached", preview)
        self.assertIn(f"Would remove o/{old_key}", preview)
        self.assertIn("Left 1 entries unexamined", preview)
        self.assertTrue(old.exists())
        self.assertIn(f"Removed o/{old_key}", self.cli(*args, "--apply"))
        self.assertFalse(old.exists())
        self.assertEqual(old_owner.stat().st_size, 0)
        self.assertTrue(obj.exists() and owner.stat().st_size > 0)
        self.assertIn(f"Short by {1024**2 - obj.stat().st_size} bytes", self.cli(*args))
        self.assertIn("Short by 1048576 bytes", self.cli(*args, "--days", "90"))

    def test_global_gc_byte_target_skips_ineligible_zir(self):
        root, put, data = self.global_fixture()
        # Expand the string table to give each record slightly over 1 MiB.
        large = data[:4] + struct.pack("=I", 1024**2 + 1) + data[8:58] + bytes(1024**2) + data[58:]
        first, second, busy = [put("z/" + key * 32, large) for key in "210"]
        age(busy, 60 * DAY)
        age(first, 50 * DAY)
        args = ("global", "gc", "--reclaim-mib", "1")
        with busy.open("rb") as file:
            fcntl.flock(file, fcntl.LOCK_SH)
            self.assertIn("1 busy", self.cli(*args))
            self.assertIn("Target: 1 MiB reached", self.cli(*args, "--apply"))
        self.assertTrue(busy.exists() and second.exists())
        self.assertFalse(first.exists())
        for extra in [("0",), ("-2",), ("1.0",), ("1", "--reclaim-mib", "1"), ("18446744073709551615",), ()]:
            self.cli("global", "gc", "--apply", "--reclaim-mib", *extra, status=1)
        self.assertTrue(busy.exists() and second.exists())

    def test_object_gc_preserves_other_caches_and_manifest_identity(self):
        root, owner, marker, obj, put = self.paired_fixture()
        inode = owner.stat().st_ino
        unrelated = root / "o" / ("f" * 32)
        unrelated.mkdir()
        put("o/" + unrelated.name + "/input.o", obj.read_bytes())
        age(unrelated, 40 * DAY)
        put("p/download")
        put("z/" + "3" * 32)
        args = ("global", "gc", "--objects")
        self.assertIn("Preview: 0 paired", self.cli(*args, "--days", "60"))
        self.cli(*args, "--objects", "--apply", status=1)
        self.cli("global", "gc", "--apply")
        self.assertTrue(obj.exists())
        before = {p: p.read_bytes() for p in root.rglob("*") if p.is_file()}
        preview = self.cli(*args, "--explain")
        self.assertIn(f"Would remove o/{obj.parent.name}", preview)
        self.assertIn(f"would invalidate h/{owner.name}", preview)
        self.assertEqual(before, {p: p.read_bytes() for p in root.rglob("*") if p.is_file()})
        self.assertIn("Removed: 1 paired", self.cli(*args, "--apply"))
        self.assertEqual(owner.stat().st_ino, inode)
        self.assertFalse(obj.parent.exists())
        before.pop(obj)
        before[owner] = b""
        self.assertEqual(before, {p: p.read_bytes() for p in root.rglob("*") if p.is_file()})
        self.assertIn("Removed: 0 paired", self.cli(*args, "--apply"))

    def test_object_gc_blocks_dependency_changes_and_locks(self):
        root, owner, marker, obj, put = self.paired_fixture()
        args = ("global", "gc", "--objects", "--apply")
        data = owner.read_bytes()
        def retained(reason):
            self.assertIn(reason, self.cli(*args))
            self.assertTrue(obj.is_file())
            self.assertEqual(data, owner.read_bytes())
        for path in [obj, owner, obj.parent]:
            age(path, 1)
            retained("1 recent")
            age(path, 40 * DAY)
        with obj.open("rb") as file:
            fcntl.flock(file, fcntl.LOCK_SH)
            retained("1 busy")
        other = put("h/" + "a" * 32 + ".txt",
                    f"0\n10 2 3 {'b'*32} 1 cache/o/{obj.parent.name}/input.o\n".encode())
        retained("1 referenced")
        with other.open("rb") as file:
            fcntl.flock(file, fcntl.LOCK_SH)
            self.assertIn("manifests in use", self.cli(*args, status=1))
        other.write_text("unknown")
        self.cli(*args, status=1)
        self.assertEqual(data, owner.read_bytes())
        other.unlink()
        marker.unlink()
        retained("1 unknown")

    def test_object_gc_rejects_extra_files_and_links(self):
        root, owner, marker, obj, put = self.paired_fixture()
        args = ("global", "gc", "--objects", "--apply")
        data = owner.read_bytes()
        def check():
            age(obj.parent, 40 * DAY)
            self.assertIn("1 unknown", self.cli(*args))
            self.assertEqual(data, owner.read_bytes())
        extra = obj.parent / "other.o"
        extra.write_bytes(obj.read_bytes())
        age(extra, 40 * DAY)
        check()
        extra.unlink()
        extra.symlink_to(marker)
        check()
        extra.unlink()
        os.link(obj, root / "p" / "link")
        check()
        (root / "p" / "link").unlink()
        obj.write_bytes(b"?" * 128)
        age(obj, 40 * DAY)
        check()

    def test_global_gc_protects_references_links_and_opaque_files(self):
        root, put, data = self.global_fixture()
        candidate = put("z/" + "0" * 32)
        recent = put("z/" + "1" * 32)
        age(recent, 2 * DAY)
        hard = put("z/" + "2" * 32)
        os.link(hard, root / "p" / "shared")
        for k in "345":
            put("z/" + k * 32)
        put("h/" + "a" * 32, b"\0/some/path/z/" + b"3" * 32 + b"\0")
        put("h/" + "b" * 32 + ".txt", b"0 z/" + b"4" * 32 + b"\n")
        put("h/" + "5" * 32, b"")
        put("z/" + "6" * 32, data[:-1])
        put("z/" + "7" * 32, data[:48] + b"\xfa" + data[49:])
        put("z/" + "8" * 32, data[:49] + b"\xff" * 4 + data[53:])
        put("z/" + "9" * 32, b"\xff" * 48)
        put("z/" + "e" * 32, data[:-4] + b"\x01\0\0\0")
        put("z/not-a-key")
        put("z/" + "F" * 32)
        for group in ("p", "o", "tmp", "b"):
            put(group + "/" + "d" * 32)
        (root / "z" / ("a" * 32)).symlink_to(root / "p" / ("d" * 32))
        (root / "z" / ("b" * 32)).mkdir()
        put("z/" + "b" * 32 + "/" + "c" * 32)
        def snapshot():
            return {p: (p.lstat().st_ino, p.lstat().st_mtime_ns, p.read_bytes())
                    for p in root.rglob("*") if p.is_file()}
        before = snapshot()
        self.assertIn("Preview: 0 ZIR", self.cli("global", "gc", "--days", "50"))
        self.assertIn("Preview: 2 ZIR", self.cli("global", "gc", "--days", "1"))
        preview = self.cli("global", "gc", "--explain")
        self.assertIn("3 referenced, 1 linked", preview)
        self.assertIn("Would remove z/" + candidate.name, preview)
        self.assertIn("Preview: 1 ZIR", preview)
        self.assertEqual(before, snapshot())
        self.cli("build", ZCACHE_AUTO_GC="always", ZCACHE_MAX_MIB="1")
        self.cli("gc", "--apply")
        self.assertEqual(before, snapshot())
        self.assertIn("Removed: 1 ZIR", self.cli("global", "gc", "--apply"))
        before.pop(candidate)
        self.assertEqual(before, snapshot())
        self.assertIn("Removed: 0 ZIR", self.cli("global", "gc", "--apply"))

    def test_global_gc_legacy_root_needs_matching_version_and_layout(self):
        root, put, _ = self.global_fixture()
        header = struct.pack("=4I4Q", 2, 1, 10, 0, 42, 30, 100, 0)
        def legacy(line=1, node=0, decls=1, flags=2):
            instructions = struct.pack("=BBIHHQ", 253, 2, 2, 0, flags, 0)
            extra = struct.pack("=10I", 0, 0, 1, 2, 3, 4, line, node, decls, 1)
            return header + instructions + b"\0" + extra
        old = put("z/" + "0" * 32, legacy())
        put("z/" + "1" * 32, legacy(node=1))
        put("z/" + "2" * 32, legacy(decls=2))
        put("z/" + "3" * 32, legacy(flags=0))
        put("z/" + "4" * 32, legacy(line=100))
        self.assertIn("Removed: 0 ZIR", self.cli("global", "gc", "--apply"))
        version = "0.17.0-dev.1818+7051f8e73"
        b = root / "b" / ("1" * 32)
        b.mkdir()
        (b / "builtin.zig").write_text(f'pub const zig_version_string = "{version}";\n')
        preview = self.cli("global", "gc", "--explain")
        self.assertIn("Preview: 1 ZIR", preview)
        self.assertIn(version, preview)
        self.assertTrue(old.exists())
        self.assertIn("Removed: 1 ZIR", self.cli("global", "gc", "--apply"))
        self.assertFalse(old.exists())
        self.assertEqual(4, len(list((root / "z").iterdir())))

    def test_global_gc_locks_and_unverified_root(self):
        root, put, _ = self.global_fixture()
        target = put("z/" + "0" * 32)
        manifest = put("h/" + "a" * 32)
        with target.open("rb") as file:
            fcntl.flock(file, fcntl.LOCK_SH)
            self.assertIn("1 busy", self.cli("global", "gc", "--apply"))
        with manifest.open("rb") as file:
            fcntl.flock(file, fcntl.LOCK_SH)
            self.assertIn("manifests in use", self.cli("global", "gc", "--apply", status=1))
        link = root / "h" / ("b" * 32)
        link.symlink_to(target)
        self.cli("global", "gc", "--apply", status=1)
        link.unlink()
        alias = self.base / "alias"
        alias.symlink_to(root)
        self.cli("global", "gc", "--apply", status=1, ZIG_GLOBAL_CACHE_DIR=str(alias))
        (root / "z").rename(root / "saved")
        (root / "z").symlink_to(root / "saved")
        self.cli("global", "gc", "--apply", status=1)
        (root / "z").unlink()
        (root / "saved").rename(root / "z")
        self.stub.write_text("#!/bin/sh\necho 0.16.0\n")
        self.assertIn("requires Zig", self.cli("global", "gc", "--apply", status=1))
        next((root / "b").glob("*/builtin.zig")).write_text("other version")
        self.cli("global", "gc", "--apply", real=True, status=1)
        self.assertTrue(target.exists())

    def test_global_gc_invalid_args_and_missing_cache(self):
        root = self.base / "absent"
        self.env["ZIG_GLOBAL_CACHE_DIR"] = str(root)
        for args in [("--days",), ("--days", "0"), ("--days", "-1"), ("--days", "2.5"),
                     ("--days", "1", "--days", "3"), ("--apply", "--apply"), ("--all",)]:
            self.assertIn("use global gc", self.cli("global", "gc", *args, status=1))
        self.assertIn("does not exist", self.cli("global", "gc", "--apply", real=True))
        self.cli("global", "gc", "--apply", status=1, ZIG_GLOBAL_CACHE_DIR="relative")
        self.assertFalse(root.exists() or self.store.exists())

    def test_real_global_gc_and_regeneration(self):
        root = self.base / "isolated-global"
        self.env["ZIG_GLOBAL_CACHE_DIR"] = str(root)
        (self.base / "main.zig").write_text('pub fn main() void { @import("std").debug.print("ok", .{}); }\n')
        def build(local):
            subprocess.run(["zig", "build-exe", "main.zig", "-O", "ReleaseSmall", "--cache-dir", local],
                           cwd=self.base, env=self.env, check=True, timeout=180)
            result = subprocess.run([self.base / "main"], capture_output=True, check=True)
            self.assertEqual(result.stderr, b"ok")
        build("first")
        objects = self.cli("global", "objects", "--explain", real=True)
        pairs = re.findall(r"^paired o/(\w{32}) +\d+ bytes +(\w{32})$", objects, re.M)
        self.assertTrue(pairs, objects)
        for key, name in pairs:
            # cache-cat can compile its own runner. Keep it out of the fixture.
            detail = subprocess.check_output(["zig", "cache-cat", root / "h" / name],
                                             text=True, timeout=180)
            self.assertIn(f'.discovered_hash = "{key}"', detail)
        for area in ["o", "h"]:
            for path in (root / area).rglob("*"):
                age(path, 40 * DAY)
        args = ("global", "gc", "--objects", "--explain")
        preview = self.cli(*args, real=True)
        planned = re.findall(r"Would remove o/(\w{32}) +\d+ bytes +would invalidate h/(\w{32})", preview)
        self.assertTrue(planned, preview)
        applied = self.cli(*args, "--apply", real=True)
        self.assertEqual(planned, re.findall(r"Removed o/(\w{32}) +\d+ bytes +invalidated h/(\w{32})", applied))
        for key, name in planned:
            self.assertFalse((root / "o" / key).exists())
            self.assertEqual((root / "h" / name).read_bytes(), b"")
        build("first")
        build("other-project")
        self.assertTrue(any((root / "o" / key).exists() and (root / "h" / name).stat().st_size
                            for key, name in planned))
        self.assertIn("Preview: 0 ZIR", self.cli("global", "gc", real=True))
        for f in (root / "z").iterdir():
            age(f, 40 * DAY)
        preview = self.cli("global", "gc", "--explain", real=True)
        keys = set(re.findall(r"Would remove z/(\w{32})", preview))
        self.assertTrue(keys, preview[:600])
        self.assertTrue(all((root / "z" / k).is_file() for k in keys))
        applied = self.cli("global", "gc", "--apply", "--explain", real=True)
        self.assertEqual(keys, set(re.findall(r"Removed z/(\w{32})", applied)))
        self.assertFalse(any((root / "z" / k).exists() for k in keys))
        self.assertIn("Preview: 0 ZIR", self.cli("global", "gc", real=True))
        build("second")
        self.assertTrue(any((root / "z" / k).is_file() for k in keys))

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
        self.assertIn("Generation 2", result)
        self.assertEqual(1, len(list(local.glob("o/*/interrupted"))))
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
        self.assertFalse((local / "o" / third).exists())
        for key in (first, fourth):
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
        self.assertTrue((local / "o" / fourth).is_dir())
        self.assertFalse((local / "o" / first).exists())

    def test_pressure_retires_old_test_runs_without_losing_warm_hits(self):
        repo = self.base / "testruns"
        repo.mkdir()
        subprocess.run(["zig", "init"], cwd=repo, env=self.env, check=True, capture_output=True)
        source = repo / "src/main.zig"
        def build(i, **options):
            source.write_text(f'test "iteration {i}" {{ try @import("std").testing.expect(true); }}\n')
            return self.cli("build", "test", "--summary", "all", cwd=repo, real=True, **options)
        for i in range(3):
            build(i, ZCACHE_AUTO_GC="off")
        local = next(self.store.glob("*/local"))
        before = set(local.glob("o/*/test"))
        self.assertEqual(4, len(before))
        self.assertNotIn("Would remove", self.cli("gc", real=True))
        small = dict(ZCACHE_MAX_MIB="1", ZCACHE_KEEP_GENERATIONS="2")
        preview = self.cli("gc", "--explain", real=True, **small)
        self.assertIn("superseded test executable", preview)
        self.assertIn("MiB referenced", self.cli("stats", **small))
        self.assertEqual(before, set(local.glob("o/*/test")))
        key = re.search(r"Would invalidate h/(\w{32})", preview)[1]
        ref = local / "h" / key
        original = ref.read_bytes()
        inode = ref.stat().st_ino
        old = re.search(rb"o/(\w{32})/test", original)[1].decode()
        binary = local / "o" / old / "test"
        with binary.open("rb") as file:
            fcntl.flock(file, fcntl.LOCK_SH)
            self.cli("gc", "--apply", real=True, **small)
        self.assertEqual(original, ref.read_bytes())
        # A second consumer vetoes the exception for leaf test runs.
        duplicate = local / "h" / ("e" * 32)
        duplicate.write_bytes(original)
        self.cli("gc", "--apply", real=True, **small)
        self.assertTrue(binary.exists())
        duplicate.unlink()
        self.assertIn(old, self.cli("gc", "--apply", real=True, **small))
        self.assertFalse(binary.exists())
        self.assertEqual((inode, 0), (ref.stat().st_ino, ref.stat().st_size))
        self.assertEqual(3, len(list(local.glob("o/*/test"))))
        # Zig can reuse and clear the same inode after GC. Its new miss
        # must never be retired based on an older receipt.
        expire_receipts(local)
        age(ref, 3 * DAY)
        self.cli("gc", "--apply", real=True)
        self.assertTrue(ref.exists())
        self.assertNotIn(key, (local / ".zig-cache-reclaim-v1").read_text())
        del small["ZCACHE_KEEP_GENERATIONS"]
        self.assertIn("superseded test executable", self.cli("gc", "--apply", "--explain", real=True, **small))
        self.assertEqual(2, len(list(local.glob("o/*/test"))))
        warm = self.cli("build", "test", "--summary", "all", cwd=repo, real=True)
        self.assertEqual(2, warm.count("run test cached"))
        # Two other changes under per-build collection cannot accumulate
        # additional copies. Reverting to an evicted version must also work.
        for i in (3, 4, 0):
            build(i, ZCACHE_AUTO_GC="always", **small)
            self.assertEqual(2, len(list(local.glob("o/*/test"))))
        warm = self.cli("build", "test", "--summary", "all", cwd=repo, real=True)
        self.assertEqual(2, warm.count("run test cached"))

    def test_pressure_retires_leaf_test_with_generated_and_absolute_inputs(self):
        repo = self.base / "fixtures"
        repo.mkdir()
        (repo / "build.zig").write_text("""const std = @import("std");
pub fn build(b: *std.Build) void {
    const tests = b.addTest(.{ .name = "test-pkg-core", .root_module = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = b.graph.host,
    }) });
    const run = b.addRunArtifact(tests);
    run.addFileInput(b.addWriteFiles().add("fixture.bin", "generated"));
    run.addFileInput(b.path("fixture.json"));
    b.step("test", "Run tests").dependOn(&run.step);
}
""")
        fixture = repo / "fixture.json"
        fixture.write_text("{}")
        source = repo / "main.zig"
        def build():
            return self.cli("build", "test", "--summary", "all", real=True, cwd=repo,
                            ZCACHE_AUTO_GC="off")
        source.write_text('test "before" {}\n')
        build()
        local, = self.store.glob("*/local")
        old, = local.glob("o/*/test-pkg-core")
        generated, = local.glob("o/*/fixture.bin")
        source.write_text('test "after" {}\n')
        build()
        small = dict(real=True, ZCACHE_MAX_MIB="1")
        preview = self.cli("gc", "--explain", **small)
        self.assertIn("superseded test executable", preview)
        key = re.search(r"Would invalidate h/(\w{32})", preview)[1]
        ref = local / "h" / key
        original = ref.read_bytes()
        for path in (old.relative_to(local), generated.relative_to(local), fixture):
            self.assertIn(os.fsencode(path), original)
        # The run must be the only consumer and have no useful output.
        duplicate = local / "h" / ("e" * 32)
        duplicate.write_bytes(original)
        self.assertNotIn(old.parent.name, self.cli("gc", **small))
        duplicate.unlink()
        # A second test input makes the consumer ambiguous. Keep the binary.
        ref.write_bytes(original.replace(b"fixture.json", b"another/test"))
        self.assertNotIn(old.parent.name, self.cli("gc", **small))
        ref.write_bytes(original)
        text = subprocess.check_output(["zig", "cache-cat", ref], text=True)
        output = re.search(r'\.discovered_hash = "(\w{32})"', text)[1]
        for name in (key, output):
            directory = local / "o" / name
            directory.mkdir(exist_ok=True)
            extra = directory / "keep"
            extra.write_bytes(b"downstream")
            self.assertNotIn(old.parent.name, self.cli("gc", **small))
            extra.unlink()
        self.assertEqual(original, ref.read_bytes())
        self.assertIn(old.parent.name, self.cli("gc", "--apply", **small))
        self.assertFalse(old.exists())
        self.assertEqual(b"", ref.read_bytes())
        self.assertEqual(b"generated", generated.read_bytes())
        self.assertEqual("{}", fixture.read_text())
        self.assertIn("run test test-pkg-core cached", build())
        source.write_text('test "before" {}\n')
        build()
        self.assertIn("run test test-pkg-core cached", build())

    @unittest.skipUnless(sys.platform == "darwin", "requires macOS strip")
    def test_strip_only_reclaims_verified_superseded_chain_and_its_own_receipt(self):
        repo = self.base / "strip"
        repo.mkdir()
        (repo / "build.zig").write_text("""const std = @import("std");
pub fn build(b: *std.Build) void {
    const exe = b.addExecutable(.{ .name = "demo", .root_module = b.createModule(.{
        .root_source_file = b.path("main.zig"), .target = b.graph.host,
        .optimize = .ReleaseFast, .strip = true,
    }) });
    const strip = b.addSystemCommand(&.{ "xcrun", "strip", "-x", "-o" });
    const result = strip.addOutputFileArg("demo");
    strip.addFileArg(exe.getEmittedBin());
    b.getInstallStep().dependOn(&b.addInstallBinFile(result, "demo").step);
}
""")

        def build(version, **env):
            (repo / "main.zig").write_text(
                'pub fn main() void { @import("std").debug.print("' + version + '", .{}); }\n')
            return self.cli("build", "--summary", "all", real=True, cwd=repo, **env)

        build("first", ZCACHE_AUTO_GC="off")
        local, = self.store.glob("*/local")
        parent, = local.glob("o/*/demo_zcu.o")
        old = parent.with_name("demo")
        stripped, = set(local.glob("o/*/demo")) - {old}
        self.assertLess(stripped.stat().st_size, old.stat().st_size)
        build("second", ZCACHE_AUTO_GC="off")
        current = set(local.glob("o/*/demo")) - {old, stripped}
        self.assertEqual(len(current), 2)
        (local / "padding").write_bytes(bytes(1024**2))
        small = dict(real=True, ZCACHE_MAX_MIB="1")
        preview = self.cli("gc", "--explain", **small)
        self.assertIn("superseded strip chain", preview)
        key = re.search(r"Would invalidate h/(\w{32})", preview)[1]
        ref = local / "h" / key
        original = ref.read_bytes()
        self.assertIn(os.fsencode(old.relative_to(local)), original)
        self.assertNotIn(old.parent.name, self.cli("gc", ZCACHE_KEEP_GENERATIONS="2", **small))
        with stripped.open("rb") as f:
            fcntl.flock(f, fcntl.LOCK_SH)
            self.cli("gc", "--apply", **small)
        self.assertTrue(old.exists() and stripped.exists())
        self.assertEqual(ref.read_bytes(), original)
        # A downstream user, an additional file or a different Mach-O UUID vetoes both.
        extra = local / "h" / ("d" * 32)
        extra.write_bytes(original.replace(old.parent.name.encode(), stripped.parent.name.encode()))
        self.assertNotIn(old.parent.name, self.cli("gc", **small))
        extra.write_bytes(b"")  # unmarked compiler miss
        unknown = stripped.with_name("extra")
        unknown.touch()
        self.assertNotIn(old.parent.name, self.cli("gc", **small))
        unknown.unlink()
        binary = stripped.read_bytes()
        start = binary.index(struct.pack("<II", 0x1b, 24)) + 8
        stripped.write_bytes(binary[:start] + bytes(16) + binary[start + 16:])
        self.assertNotIn(old.parent.name, self.cli("gc", **small))
        stripped.write_bytes(binary)
        result = self.cli("gc", "--apply", "--explain", **small)
        self.assertIn("superseded strip chain", result)
        self.assertFalse(old.exists() or stripped.exists() or parent.exists())
        self.assertTrue(all(f.exists() for f in current))
        self.assertEqual(ref.read_bytes(), b"")
        self.cli("gc", "--apply", real=True)
        self.assertTrue(ref.exists())
        history = local / ".zig-cache-history-v1"
        self.assertIn(key, history.read_text())
        expire_receipts(local)
        # An old output reappearing vetoes retirement even for a marked miss.
        stripped.parent.mkdir()
        self.cli("gc", "--apply", real=True)
        self.assertTrue(ref.exists())
        stripped.parent.rmdir()
        with ref.open("rb") as f:
            fcntl.flock(f, fcntl.LOCK_SH)
            self.assertIn("WouldBlock", self.cli("gc", "--apply", real=True))
        self.assertIn("Would prune 1", self.cli("gc", real=True))
        self.assertTrue(ref.exists())
        self.assertIn("Pruned 1", self.cli("gc", "--apply", real=True))
        self.assertTrue(extra.exists())
        self.assertFalse(ref.exists())
        self.assertNotIn(key, history.read_text())
        self.assertNotIn("Skipped object analysis", self.cli("gc", **small))
        warm = self.cli("build", "--summary", "all", cwd=repo, real=True)
        self.assertRegex(warm, r"compile exe demo .*cached")
        self.assertRegex(warm, r"run xcrun.*cached")
        build("first", ZCACHE_AUTO_GC="always", ZCACHE_MAX_MIB="1")
        metrics = json.loads((self.store / ".last-gc").read_text().splitlines()[-1])["metrics"]
        self.assertGreater(metrics["strip_bytes"], 0)
        self.assertTrue(extra.exists())

    @unittest.skipUnless(sys.platform == "darwin", "requires macOS Mach-O artifacts")
    def test_cross_task_strip_and_dylib_keep_verified_newer_builds(self):
        repo = self.base / "variants"
        (repo / "src").mkdir(parents=True)
        (repo / "build.zig").write_text("""const std = @import("std");
pub fn build(b: *std.Build) void {
    const alt = b.option(bool, "alt", "Use another source") orelse false;
    const path = b.path(if (alt) "src/b.zig" else "src/a.zig");
    const exe = b.addExecutable(.{ .name = "demo", .root_module = b.createModule(.{
        .root_source_file = path, .target = b.graph.host, .optimize = .ReleaseFast, .strip = true,
    }) });
    const strip = b.addSystemCommand(&.{ "xcrun", "strip", "-x", "-o" });
    const result = strip.addOutputFileArg("demo");
    strip.addFileArg(exe.getEmittedBin());
    b.getInstallStep().dependOn(&b.addInstallBinFile(result, "demo").step);
    const lib = b.addLibrary(.{ .name = "sample", .linkage = .dynamic, .root_module = b.createModule(.{
        .root_source_file = path, .target = b.graph.host, .optimize = .ReleaseFast, .strip = true,
    }) });
    lib.install_name = "@rpath/libsample.dylib";
    b.installArtifact(lib);
}
""")
        def source(i):
            return ('pub fn main() void { @import("std").debug.print("' + str(i)
                    + '", .{}); }\nexport fn sample() u32 { return ' + str(i) + '; }\n')

        def build(alt, **options):
            return self.cli("build", "-Dalt=" + alt, "--summary", "all", real=True, cwd=repo, **options)

        original = repo / "src/a.zig"
        original.write_text(source(1))
        (repo / "src/b.zig").write_text(source(2))
        build("false", ZCACHE_AUTO_GC="off")
        local, = self.store.glob("*/local")
        (local / "padding").write_bytes(bytes(1024**2))
        old_lib, = local.glob("o/*/libsample.dylib")
        old_exe, = (p.with_name("demo") for p in local.glob("o/*/demo_zcu.o"))
        old_strip, = set(local.glob("o/*/demo")) - {old_exe}
        build("true", ZCACHE_AUTO_GC="off")
        new_lib, = set(local.glob("o/*/libsample.dylib")) - {old_lib}
        new_strip, = (p for p in local.glob("o/*/demo") if p != old_strip and
                      not p.with_name("demo_zcu.o").exists())
        new_exe, = set(local.glob("o/*/demo")) - {old_exe, old_strip, new_strip}
        small = dict(real=True, ZCACHE_MAX_MIB="1")

        def preview(**opts):
            return self.cli("gc", "--explain", **small, **opts)

        def protected():
            result = preview()
            self.assertNotIn("strip chain with changed", result)
            self.assertNotIn("dynamic library with changed", result)

        protected()  # A newer name match alone does not supersede a task.
        original.write_text(source(3))
        result = preview()
        self.assertIn("strip chain with changed Zig source", result)
        self.assertIn(f"Includes stripped output o/{old_strip.parent.name}", result)
        self.assertNotIn(f"Keep {old_strip.parent.name}", result)
        self.assertIn("dynamic library with changed Zig source", result)
        self.assertNotIn("Would remove", preview(ZCACHE_KEEP_GENERATIONS="2"))
        with new_strip.open("rb") as strip_file, new_lib.open("rb") as lib_file:
            for f in (strip_file, lib_file):
                fcntl.flock(f, fcntl.LOCK_SH)
            protected()
            self.cli("gc", "--apply", **small)
        self.assertTrue(all(p.exists() for p in (old_exe, old_strip, old_lib)))
        # An extra file or another install ID prevents a cross-task match.
        unexpected = old_strip.with_name("extra")
        unexpected.touch()
        lib_stat = old_lib.stat()
        binary = old_lib.read_bytes()
        self.assertIn(b"@rpath/libsample.dylib", binary)
        old_lib.write_bytes(binary.replace(b"@rpath/libsample.dylib", b"/other/libsample.dylib"))
        os.utime(old_lib, ns=(lib_stat.st_atime_ns, lib_stat.st_mtime_ns))
        protected()
        old_lib.write_bytes(binary)
        os.utime(old_lib, ns=(lib_stat.st_atime_ns, lib_stat.st_mtime_ns))
        unexpected.unlink()
        warm = build("true", ZCACHE_AUTO_GC="always", ZCACHE_MAX_MIB="1")
        self.assertRegex(warm, r"compile exe demo .*cached")
        metrics = json.loads((self.store / ".last-gc").read_text().splitlines()[-1])["metrics"]
        self.assertGreater(metrics["strip_bytes"], 0)
        self.assertGreater(metrics["dylib_bytes"], 0)
        self.assertFalse(any(p.parent.exists() for p in (old_exe, old_strip, old_lib)))
        self.assertTrue(all(p.exists() for p in (new_exe, new_strip, new_lib)))
        expire_receipts(local)
        self.assertIn("Pruned 3", self.cli("gc", "--apply", **small))
        warm = build("true", ZCACHE_AUTO_GC="off")
        self.assertRegex(warm, r"compile exe demo .*cached")
        self.assertRegex(warm, r"compile lib sample .*cached")
        self.assertRegex(warm, r"run xcrun.*cached")
        build("false", ZCACHE_AUTO_GC="off")

    def test_orphan_needs_two_sweeps_unchanged_pair_and_newer_known_output(self):
        self.env.update(ZCACHE_AUTO_GC="always", ZCACHE_MAX_MIB="1")
        local = self.register("orphan")
        current, = self.add_generations(local, [1])
        (current / "payload").unlink()
        (local / "padding").write_bytes(bytes(1024**2))

        def pair(directory, name="demo", seconds=0):
            directory.mkdir(exist_ok=True)
            for suffix, kind in (("", 2), ("_zcu.o", 1)):
                file = directory / (name + suffix)
                file.write_bytes(b"\x7fELF\x02\x01\x01" + bytes(9) + bytes([kind]) + bytes(64))
                age(file, seconds)

        def last():
            return json.loads((self.store / ".last-gc").read_text().splitlines()[-1])["metrics"]

        orphan = local / "o" / ("b" * 32)
        alien = local / "o" / ("c" * 32)
        pair(orphan, seconds=DAY * 2)
        pair(alien, "unrelated", seconds=DAY * 2)
        pair(current, seconds=DAY * 3)
        state = local / ".zig-cache-reclaim-v1"
        self.cli("gc", "--apply")
        self.assertFalse(state.exists())
        pair(current)
        self.cli("gc", "--apply", ZCACHE_KEEP_GENERATIONS="2")
        self.assertFalse(state.exists())
        for _ in range(2):
            self.assertIn("needs confirmation after 2h", self.cli("gc", "--explain"))
            self.assertFalse(state.exists())
        self.register("orphan")
        self.assertEqual(last()["pending_orphans"], 1)
        self.assertEqual(last()["pending_bytes"], 162)
        self.assertIn("Awaiting confirmation: 1", self.cli("stats"))
        self.cli("gc", "--apply")
        self.assertTrue(orphan.exists())
        expire_receipts(local, 7100)
        self.assertIn("needs confirmation after 2h", self.cli("gc", "--explain"))
        expire_receipts(local)
        original = state.read_bytes()
        state.write_bytes(original + b"x")
        self.assertIn("InvalidReclaimIndex", self.cli("gc", "--apply"))
        self.assertTrue(orphan.exists())
        state.write_bytes(original)
        # A new inode with the same size and mtime has to start again.
        binary = orphan / "demo"
        shutil.copy2(binary, orphan / "copy")
        (orphan / "copy").replace(binary)
        self.assertIn("needs confirmation", self.cli("gc", "--apply", "--explain"))
        self.assertTrue(orphan.exists())
        expire_receipts(local)
        with binary.open("rb") as file:
            fcntl.flock(file, fcntl.LOCK_SH)
            self.register("orphan")
            self.assertEqual(last()["locked_outputs"], 1)
            self.assertTrue(binary.exists())
        self.assertIn("needs confirmation", self.cli("gc", "--apply", "--explain"))
        expire_receipts(local)
        usage = local / ".zig-cache-usage-v1"
        data = f"{int(time.time())} {'a'*32} 162 {orphan.name}\n".encode()
        usage.write_bytes(hashlib.sha256(data).hexdigest().encode() + b"\n" + data)
        self.cli("gc", "--apply")
        self.assertTrue(orphan.exists())
        usage.unlink()
        self.assertIn("needs confirmation", self.cli("gc", "--apply", "--explain"))
        expire_receipts(local)
        self.assertIn("confirmed unreferenced pair", self.cli("gc", "--explain"))
        self.assertTrue(orphan.exists())
        self.register("orphan")
        self.assertEqual(last()["orphan_bytes"], 162)
        self.assertFalse(orphan.exists())
        self.assertTrue(alien.exists() and current.exists())

    @unittest.skipUnless(sys.platform == "darwin", "requires paired Zig test outputs")
    def test_unrecorded_test_requires_a_stable_unique_leaf_and_newer_pair(self):
        repo = self.base / "unrecorded"
        repo.mkdir()
        (repo / "build.zig").write_text("""const std = @import("std");
pub fn build(b: *std.Build) void {
    const tests = b.addTest(.{ .name = "test-pkg-core", .root_module = b.createModule(.{
        .root_source_file = b.path("main.zig"), .target = b.graph.host,
    }) });
    const run = b.addRunArtifact(tests);
    run.addFileInput(b.addWriteFiles().add("fixture.bin", "data"));
    const check = b.addSystemCommand(&.{ "/bin/test", "!", "-e", "fail" });
    check.setCwd(b.path("."));
    check.step.dependOn(&run.step);
    b.getInstallStep().dependOn(&check.step);
}
""")
        def build(label, status=0):
            (repo / "main.zig").write_text(f'test "{label}" {{}}\n')
            return self.cli("build", "--summary", "all", cwd=repo, status=status, real=True,
                            ZCACHE_AUTO_GC="off")

        (repo / "fail").touch()
        build("before", status=1)
        local, = self.store.glob("*/local")
        old, = local.glob("o/*/test-pkg-core")
        run, = [p for p in (local / "h").iterdir() if os.fsencode(old.relative_to(local)) in p.read_bytes()]
        history = local / ".zig-cache-history-v1"
        state = local / ".zig-cache-reclaim-v1"
        small = dict(real=True, ZCACHE_MAX_MIB="1")
        self.assertIn("Would sync history", self.cli("gc", "--explain", **small))
        self.assertFalse(history.exists())
        (repo / "fail").unlink()
        build("after")
        new, = set(local.glob("o/*/test-pkg-core")) - {old}
        fixture, = local.glob("o/*/fixture.bin")
        self.assertNotIn(old.parent.name, history.read_text())
        self.assertNotIn("only a leaf run", self.cli("gc", "--explain", ZCACHE_KEEP_GENERATIONS="2", **small))
        preview = self.cli("gc", "--explain", **small)
        self.assertIn("test with only a leaf run", preview)
        self.assertIn("Preview does not start", preview)
        self.assertFalse(state.exists())
        self.cli("gc", "--apply", **small)
        self.assertIn(old.parent.name, state.read_text())
        expire_receipts(local)
        # Replacing the run, even with identical contents, resets the grace.
        copy = local / "copy"
        shutil.copy2(run, copy)
        copy.replace(run)
        self.assertIn("needs confirmation", self.cli("gc", "--apply", "--explain", **small))
        expire_receipts(local)
        original = run.read_bytes()
        duplicate = local / "h" / ("e" * 32)
        duplicate.write_bytes(original)
        self.assertNotIn("confirmed test", self.cli("gc", "--explain", **small))
        duplicate.unlink()
        with new.open("rb") as f:
            fcntl.flock(f, fcntl.LOCK_SH)
            self.assertNotIn("confirmed test", self.cli("gc", "--explain", **small))
        self.assertTrue(old.exists() and new.exists())
        self.assertEqual(run.read_bytes(), original)
        self.assertIn("confirmed test with only a leaf run", self.cli("gc", "--apply", "--explain", **small))
        self.assertFalse(old.parent.exists())
        self.assertEqual(run.read_bytes(), b"")
        self.assertTrue(new.exists() and fixture.exists())
        self.assertIn("run test test-pkg-core cached", build("after"))
        build("before")
        self.assertIn("run test test-pkg-core cached", build("before"))

    @unittest.skipUnless(sys.platform == "darwin", "requires a paired Zig executable")
    def test_post_compile_failure_orphan_preserves_warm_successful_build(self):
        repo = self.base / "after-link"
        repo.mkdir()
        (repo / "build.zig").write_text("""const std = @import("std");
pub fn build(b: *std.Build) void {
    const exe = b.addExecutable(.{ .name = "demo", .root_module = b.createModule(.{
        .root_source_file = b.path("main.zig"), .target = b.graph.host,
    }) });
    b.installArtifact(exe);
    const check = b.addSystemCommand(&.{ "/bin/test", "!", "-e", "fail" });
    check.setCwd(b.path("."));
    check.step.dependOn(&exe.step);
    b.getInstallStep().dependOn(&check.step);
}
""")
        def build(label, status=0):
            (repo / "main.zig").write_text(
                'pub fn main() void { @import("std").debug.print("' + label + '", .{}); }\n')
            self.cli("build", cwd=repo, status=status, real=True, ZCACHE_AUTO_GC="off")

        build("A")
        local, = self.store.glob("*/local")
        first, = local.glob("o/*/demo")
        history = local / ".zig-cache-history-v1"
        saved = history.read_bytes()
        (repo / "fail").touch()
        build("B", status=1)
        failed, = set(local.glob("o/*/demo")) - {first}
        self.assertEqual(saved, history.read_bytes())
        (repo / "fail").unlink()
        build("C")
        current, = set(local.glob("o/*/demo")) - {first, failed}
        self.assertNotIn(failed.parent.name, history.read_text())
        opts = dict(real=True, ZCACHE_MAX_MIB="1")
        self.assertIn("needs confirmation", self.cli("gc", "--apply", "--explain", **opts))
        self.assertTrue(failed.exists() and current.exists())
        expire_receipts(local)
        self.assertIn("confirmed unreferenced pair", self.cli("gc", "--apply", "--explain", **opts))
        self.assertEqual([current], list(local.glob("o/*/demo")))
        warm = self.cli("build", "--summary", "all", cwd=repo, **opts)
        self.assertRegex(warm, r"compile exe demo .*cached")

    def test_pressure_requires_stale_source_and_respects_trace_and_extra_files(self):
        repo = self.base / "variants"
        repo.mkdir()
        subprocess.run(["zig", "init"], cwd=repo, env=self.env, check=True, capture_output=True)
        main = repo / "src/main.zig"
        main.write_text('pub fn main() void { @import("std").debug.print("old", .{}); }\n')
        self.cli("build", cwd=repo, real=True)
        local = next(self.store.glob("*/local"))
        old = next(local.glob("o/*/variants"))
        key = old.parent.name
        (repo / "src/next.zig").write_text(main.read_text().replace("old", "new"))
        script = repo / "build.zig"
        script.write_text(script.read_text().replace("src/main.zig", "src/next.zig"))
        self.cli("build", cwd=repo, real=True)
        small = dict(ZCACHE_MAX_MIB="1", ZCACHE_KEEP_GENERATIONS="1")
        self.assertNotIn(key, self.cli("gc", real=True, **small))
        main.write_text(main.read_text().replace("old", "alt"))
        age(local.parent, 7200)
        self.assertNotIn(key, self.cli("gc", real=True, ZCACHE_MAX_MIB="1", ZCACHE_KEEP_GENERATIONS="2"))
        extra = old.parent / "extra"
        extra.write_text("unknown")
        self.assertNotIn(key, self.cli("gc", "--apply", real=True, **small))
        extra.unlink()
        usage = local / ".zig-cache-usage-v1"
        data = f"{int(time.time())} {'a'*32} 10 {key}\n".encode()
        usage.write_bytes(hashlib.sha256(data).hexdigest().encode() + b"\n" + data)
        self.assertNotIn(key, self.cli("gc", "--apply", real=True, **small))
        usage.unlink()
        plan = self.cli("gc", "--explain", real=True, **small)
        self.assertIn("changed Zig source", plan)
        self.assertIn(key, plan)
        self.assertTrue(old.exists())
        self.assertIn(key, self.cli("gc", "--apply", real=True, **small))
        self.assertFalse(old.exists())
        self.assertNotIn("Would remove", self.cli("gc", real=True, **small))
        self.assertRegex(self.cli("build", "--summary", "all", cwd=repo, real=True),
                         r"compile exe variants .*cached")

    def test_pressure_adoption_requires_valid_receipt_and_older_pair(self):
        repo, cache = self.existing()
        original_dir = next(cache.glob("o/*"))
        text = subprocess.check_output(["zig", "cache-cat", cache / "h" / original_dir.name], text=True)
        current = original_dir.rename(cache / "o" / re.search(r'\.discovered_hash = "(\w{32})"', text)[1])
        key = "d" * 32
        prior = cache / "o" / key
        prior.mkdir()
        for directory in (prior, current):
            for file in directory.iterdir():
                file.unlink()
            (directory / "thing").write_bytes(b"\x7fELF\x02\x01\x01" + bytes(9) + b"\x02" + bytes(64))
            (directory / "thing_zcu.o").write_bytes(b"\x7fELF\x02\x01\x01" + bytes(9) + b"\x01" + bytes(64))
        for file in prior.iterdir():
            age(file, DAY)
        self.cli("adopt", "--apply", cwd=repo)
        local, = self.store.glob("*/local")
        (local / "data").write_bytes(bytes(1024**2))
        opts = dict(ZCACHE_MAX_MIB="1")
        self.assertNotIn(key, self.cli("gc", "--apply", **opts))
        self.assertFalse((local / ".zig-cache-history-v1").exists())
        self.register(repo.name)
        receipt = local.parent / ".zig-cache-origin-v1"
        original = receipt.read_bytes()
        receipt.write_bytes(b"bad")
        self.assertNotIn(key, self.cli("gc", "--apply", **opts))
        receipt.write_bytes(original)
        self.assertIn("pre-adoption compiler output", self.cli("gc", "--explain", **opts))
        self.assertIn(key, self.cli("gc", "--apply", **opts))
        self.assertFalse((local / "o" / key).exists())
        self.assertTrue((local / "o" / current.name / "thing").is_file())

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
        self.assertIn("Generation 2", result)
        self.assertEqual(1, len(list(local.glob("o/*/linuxdemo"))))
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
        self.assertIn("generation 2", self.cli("gc", "--explain", real=True, ZCACHE_KEEP_GENERATIONS="2"))
        self.assertNotIn("Would remove", self.cli("gc", real=True, ZCACHE_KEEP_GENERATIONS="2"))
        self.assertIn(first, self.cli("gc", real=True))
        # A failed Zig process must never advance the last successful snapshot.
        index_before = history.read_bytes()
        (other / "src/main.zig").write_text("invalid syntax")
        self.cli("build", cwd=other, real=True, status=1)
        self.assertEqual(history.read_bytes(), index_before)
        (other / "src/main.zig").write_text(source.read_text().replace("first", "third"))
        build(other, b"third")
        index_before = history.read_bytes()
        self.assertIn("less than 2h", self.cli("gc", "--explain", real=True, ZCACHE_MAX_MIB="2048"))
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
        self.assertIn("superseded for 2h", self.cli("gc", "--explain", real=True, ZCACHE_MAX_MIB="2048"))
        history.write_bytes(index_before)
        preview = self.cli("gc", real=True)
        self.assertIn("Would remove", preview)
        self.assertEqual(self.cli("gc", real=True), preview)
        self.assertIn(first, preview)
        self.assertEqual(index_before, history.read_bytes())
        applied = self.cli("gc", "--apply", "--explain", real=True, ZCACHE_KEEP_GENERATIONS="2")
        self.assertIn("Generation 3", applied)
        self.assertFalse((local / "o" / first).exists())
        self.assertTrue(foreign.exists())
        self.assertNotIn("Would remove", self.cli("gc", real=True, ZCACHE_KEEP_GENERATIONS="2"))
        self.assertIn("cached", build(other, b"third"))
        # The default can retire the previous generation on an active project.
        plan = self.cli("gc", "--explain", real=True)
        self.assertIn("Generation 2", plan)
        self.assertNotIn("Whole cache", plan)
        self.assertEqual(2, len(list(local.glob("o/*/demo"))))
        applied = self.cli("gc", "--apply", "--explain", real=True)
        self.assertIn("Over budget by", applied)
        self.assertEqual(1, len(list(local.glob("o/*/demo"))))
        self.assertTrue(foreign.exists() and history.is_file())
        self.assertRegex(build(other, b"third"), r"compile exe demo .*cached")
        build(repo, b"first")
        self.assertFalse((repo / ".zig-cache").exists())

    def test_gc_syncs_settled_outputs_and_repairs_vanished_current_outputs(self):
        repo = self.base / "settled"
        repo.mkdir()
        (repo / "build.zig").write_text("""const std = @import("std");
pub fn build(b: *std.Build) void {
    const exe = b.addExecutable(.{ .name = "demo", .root_module = b.createModule(.{
        .root_source_file = b.path("main.zig"), .target = b.graph.host,
    }) });
    b.installArtifact(exe);
    const check = b.addSystemCommand(&.{ "/bin/test", "!", "-e", "fail" });
    check.setCwd(b.path("."));
    check.step.dependOn(&exe.step);
    b.getInstallStep().dependOn(&check.step);
}
""")
        def build(label, status=0):
            (repo / "main.zig").write_text(
                'pub fn main() void { @import("std").debug.print("' + label + '", .{}); }\n')
            self.cli("build", cwd=repo, status=status, real=True, ZCACHE_AUTO_GC="off")

        build("v1")
        local, = self.store.glob("*/local")
        first, = local.glob("o/*/demo")
        (repo / "fail").touch()
        build("v2", status=1)
        second, = set(local.glob("o/*/demo")) - {first}
        # Without a third successful build, stats and GC sync the settled output instead of failing.
        small = dict(real=True, ZCACHE_MAX_MIB="1")
        self.assertIn("1 settled task will sync", self.cli("stats", **small))
        preview = self.cli("gc", "--explain", **small)
        self.assertIn("Would sync history for 1 settled task", preview)
        self.assertIn(first.parent.name, preview)
        self.assertTrue(first.exists() and second.exists())
        applied = self.cli("gc", "--apply", "--explain", **small)
        self.assertIn("Synced history for 1 settled task", applied)
        self.assertFalse(first.exists())
        self.assertTrue(second.exists())

        # Externally deleting a recorded current output directory retires that vanished
        # history row instead of permanently wedging future builds and sweeps.
        shutil.rmtree(second.parent)
        self.assertIn("1 vanished task can be repaired", self.cli("stats", **small))
        self.assertIn("Would repair history for 1 vanished task", self.cli("gc", "--explain", **small))
        # Scratch cleanup remains isolated even if another broken row triggers MissingManifest.
        history = local / ".zig-cache-history-v1"
        stale_obj = self.scratch_object(local, "0123456789abcdef", 2 * DAY)
        saved_hist = history.read_bytes()
        bad_task, bad_out = "e" * 32, "f" * 32
        (local / "o" / bad_out).mkdir()
        raw = saved_hist.split(b"\n", 1)[1] + f"{bad_task} {bad_out} 0\n".encode()
        history.write_bytes(hashlib.sha256(raw).hexdigest().encode() + b"\n" + raw)
        self.assertIn("MissingManifest", self.cli("gc", "--apply", **small))
        self.assertFalse(stale_obj.exists())
        (local / "o" / bad_out).rmdir()
        history.write_bytes(saved_hist)
        self.assertIn("Repaired history for 1 vanished task", self.cli("gc", "--apply", "--explain", **small))
        self.assertNotIn("HistoryOutOfDate", self.cli("gc", "--apply", **small))

    def test_ctime_resilience_deleted_sources_archives_and_subprocess_isolation(self):
        # 1. Subprocess ZIG_LOCAL_CACHE_DIR isolation, --build-file=, and non-inherited lock FD.
        parent = self.base / "parent-proj"
        child = self.base / "child-proj"
        for p in (parent, child):
            p.mkdir()
            (p / "build.zig").touch()
        self.stub.write_text(f"""#!/bin/sh
if [ "$1" = version ]; then echo 0.17.1; exit 0; fi
if [ "${{SPAWN_CHILD:-0}}" = 1 ]; then
    SPAWN_CHILD=0 "{BIN}" build "--build-file={child / 'build.zig'}"
    sleep 5 >/dev/null 2>&1 &
    exit 7
fi
printf '%s\\n' "$ZIG_LOCAL_CACHE_DIR"
""")
        self.cli("build", cwd=parent, status=7, SPAWN_CHILD="1")
        caches = sorted(self.store.glob("*/local"))
        self.assertEqual(2, len(caches))
        # Background sleep from failed parent build must not hold the parent project lock.
        self.assertIn("Busy projects skipped: 0.", self.cli("gc", "--apply"))

        # 2. Custom-prefix mktemp directory expiry and slight future trace clock skew.
        with tempfile.TemporaryDirectory(prefix="mecari-check.") as tmp:
            troot = Path(tmp).resolve()
            tlocal = Path(self.cli("build", cwd=troot, ZCACHE_AUTO_GC="off").strip())
            (tlocal / "blob").write_bytes(bytes(1100000))
        age(tlocal.parent, 3700)
        usage = caches[0] / ".zig-cache-usage-v1"
        future = f"{int(time.time()) + 30} {'a'*32} 10 {'b'*32}\n".encode()
        usage.write_bytes(hashlib.sha256(future).hexdigest().encode() + b"\n" + future)
        out = self.cli("gc", "--apply", "--explain", ZCACHE_MAX_MIB="1")
        self.assertNotIn("InvalidUsage", out)
        self.assertIn("vanished temporary project", out)
        self.assertFalse(tlocal.exists())
        usage.unlink()

        # 3. Deleted non-src Zig source, static archive pressure GC, and ctime-only refresh on empty receipt.
        repo = self.base / "libproj"
        repo.mkdir()
        (repo / "a.zig").write_text("export fn val() u32 { return 1; }\n")
        (repo / "b.zig").write_text("export fn val() u32 { return 2; }\n")
        (repo / "build.zig").write_text("""const std = @import("std");
pub fn build(b: *std.Build) void {
    const use_b = b.option(bool, "b", "Use b") orelse false;
    const lib = b.addLibrary(.{ .name = "core", .linkage = .static, .root_module = b.createModule(.{
        .root_source_file = b.path(if (use_b) "b.zig" else "a.zig"), .target = b.graph.host,
    }) });
    b.installArtifact(lib);
}
""")
        self.cli("build", cwd=repo, real=True, ZCACHE_AUTO_GC="off")
        lib_local, = (p for p in self.store.glob("libproj-*/local"))
        old_lib, = lib_local.glob("o/*/libcore.a")
        self.cli("build", "-Db=true", cwd=repo, real=True, ZCACHE_AUTO_GC="off")
        new_lib, = set(lib_local.glob("o/*/libcore.a")) - {old_lib}
        (lib_local / "pad").write_bytes(bytes(1100000))
        small = dict(real=True, ZCACHE_MAX_MIB="1")
        # Removing a.zig marks its manifest stale even outside src/.
        (repo / "a.zig").unlink()
        applied = self.cli("gc", "--apply", "--explain", **small)
        self.assertIn("changed Zig source", applied)
        self.assertFalse(old_lib.exists())
        self.assertTrue(new_lib.exists())
        # Bump ctime alone on the invalidated 0-byte manifest; receipt must survive and prune after 2h.
        empty_h, = (p for p in (lib_local / "h").glob("?" * 32) if p.stat().st_size == 0)
        before_st = empty_h.stat()
        empty_h.chmod(0o600)
        empty_h.chmod(before_st.st_mode & 0o777)
        self.assertEqual(before_st.st_mtime_ns, empty_h.stat().st_mtime_ns)
        expire_receipts(lib_local)
        self.assertIn("Pruned 1 GC-created empty manifests", self.cli("gc", "--apply", **small))
        self.assertFalse(empty_h.exists())


if __name__ == "__main__":
    unittest.main(verbosity=2)
