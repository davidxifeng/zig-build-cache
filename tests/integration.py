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
import tempfile
import time
import unittest

BIN = Path(os.environ.get("ZCACHE_BIN", "zig-out/bin/zig-cache")).resolve()
SHIM = Path(__file__).resolve().parents[1] / "scripts" / "zig-cache-shim"
DAY = 86400


def age(path, seconds):
    t = time.time() - seconds
    os.utime(path, (t, t))


def payload(local, size):
    with (local / "payload").open("wb") as f:
        f.truncate(size)


def write_index(path, body):
    path.write_bytes(hashlib.sha256(body).hexdigest().encode() + b"\n" + body)


class Cli(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="zig cache ")
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name).resolve()
        self.store = self.base / "managed" / "v1"
        self.env = {k: v for k, v in os.environ.items()
                    if not k.startswith("ZCACHE_") and k != "ZIG_LOCAL_CACHE_DIR"}
        self.env.update(ZCACHE_HOME=str(self.store.parent), ZCACHE_MIN_FREE_MIB="0", NO_COLOR="1")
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
        self.assertIn("No managed caches", self.cli("gc", ZCACHE_KEEP_GENERATIONS="0"))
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
        age(cold.parent, 7 * 3600)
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
        self.assertIn("cold build already", self.cli("gc", "--explain", ZCACHE_MAX_MIB="1"))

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

    def test_automatic_budget_pressure_respects_lru_and_recent_use(self):
        oldest, newer, recent = [self.register(n) for n in ("old", "new", "recent")]
        for local in (oldest, newer, recent):
            payload(local, 450000)
        age(oldest.parent, 8 * 3600)
        age(newer.parent, 7 * 3600)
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
        payload(recent, 800000)
        age(newer.parent, 5 * 3600)
        self.assertIn("used within 6h", self.cli("gc", "--explain", "--apply"))
        self.assertTrue(recent.exists() and newer.exists())
        age(newer.parent, 6 * 3600)
        self.cli("gc", "--apply")
        self.assertFalse(newer.exists())
        self.assertTrue(recent.exists())

    def test_cold_build_growth_reset_cooldown_and_expiry(self):
        self.stub.write_text("""#!/bin/sh
if [ "$1" = version ]; then echo 0.17.1; exit 0; fi
if [ "${STATUS:-0}" != 0 ]; then exit "$STATUS"; fi
dd if=/dev/zero of="$ZIG_LOCAL_CACHE_DIR/output" bs=1048576 count=2 2>/dev/null || exit 1
echo "$ZIG_LOCAL_CACHE_DIR"
""")
        self.env.update(ZCACHE_MAX_MIB="1", ZCACHE_AUTO_GC="always")
        # A failed initial build still lets the first successful build record the cold size.
        (self.base / "big").mkdir()
        self.cli("build", cwd=self.base / "big", STATUS="1", status=1)
        local = self.register("big")
        anchor = local.parent.stat().st_ino
        self.assertIn("cold build already", self.cli("gc", "--explain"))
        age(local.parent, 7 * 3600)
        self.cli("gc", "--apply")
        self.assertTrue(local.exists())
        payload(local, 1024**2 + 1)
        self.assertIn("Would remove", self.cli("gc"))
        self.assertFalse((local.parent / ".last-reset").exists())
        self.cli("build", cwd=self.base / "big")
        self.assertFalse(local.exists())
        self.assertFalse((local.parent / ".cold-size").exists())
        self.assertEqual(local.parent.stat().st_ino, anchor)
        self.assertEqual(self.register("big"), local)
        payload(local, 2 * 1024**2)
        self.assertIn("reset recently", self.cli("gc", "--apply", "--explain"))
        self.register("big")
        # Hard ceiling (> cap + limit) breaches 1h cooldown after 15 minutes.
        payload(local, 3 * 1024**2)
        age(local.parent / ".last-reset", 15 * 60)
        self.cli("build", cwd=self.base / "big")
        self.assertFalse(local.exists())
        self.assertFalse((local.parent / ".cold-size").exists())
        self.assertEqual(self.register("big"), local)
        payload(local, 2 * 1024**2)
        age(local.parent / ".last-reset", 3600)
        self.cli("build", cwd=self.base / "big")
        self.assertFalse(local.exists())
        self.assertFalse((local.parent / ".cold-size").exists())
        self.register("big")
        age(local.parent, 7 * DAY)
        self.cli("gc", "--apply")
        self.assertFalse(local.exists())
        self.assertFalse((local.parent / ".cold-size").exists())

    def test_no_manifest_history_trace_or_compiler_required(self):
        local = self.register("project")
        for sub in ("h", "o", "tmp", "z"):
            (local / sub).mkdir()
            (local / sub / "arbitrary").write_text("bad")
        for name in ("history", "usage", "reclaim"):
            (local / f".zig-cache-{name}-v1").write_text("invalid")
        payload(local, 1100000)
        self.assertIn("Invalid trace data", self.cli("stats"))
        env = dict(ZCACHE_ZIG=str(self.base / "missing"), ZCACHE_MAX_MIB="1")
        before = {p: p.lstat().st_mtime_ns for p in self.store.rglob("*")}
        self.assertIn("project exceeds budget", self.cli("gc", "--explain", **env))
        self.assertEqual(before, {p: p.lstat().st_mtime_ns for p in self.store.rglob("*")})
        self.cli("gc", "--apply", **env)
        self.assertFalse(local.exists())
        self.assertTrue((local.parent / "owner").exists())

    def test_interrupted_removal_only_resumes_verified_directory(self):
        local = self.register("project")
        payload(local, 5000)
        trash = local.rename(local.parent / ".removing")
        self.cli("gc", "--apply")
        self.assertTrue(trash.exists())
        marker = local.parent / ".last-reset"
        write_index(marker, b"0")
        self.cli("gc", "--apply")
        self.assertTrue(trash.exists())
        write_index(marker, str(trash.stat().st_ino).encode())
        self.register("project")
        used = local.parent.stat().st_mtime_ns
        self.assertIn("Pending removal", self.cli("gc"))
        self.cli("stats")
        self.assertTrue(trash.exists())
        self.cli("gc", "--apply")
        self.assertTrue(local.exists())
        self.assertFalse(trash.exists())
        self.assertEqual(used, local.parent.stat().st_mtime_ns)
        outside = self.base / "outside"
        outside.mkdir()
        (outside / "important").touch()
        trash.symlink_to(outside)
        write_index(marker, str(outside.stat().st_ino).encode())
        self.cli("gc", "--apply")
        self.assertTrue((outside / "important").exists() and trash.is_symlink())

    def test_busy_estimate_never_drives_eviction(self):
        local = self.register("compiling")
        other = self.register("other")
        payload(other, 300000)
        age(other.parent, 2 * DAY)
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
            self.assertTrue(other.exists())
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
                payload(local, 1100000)
                sweep = self.store / ".last-gc"
                age(sweep, seconds)
                self.cli("build", cwd=self.base / name, NESTED="1")
                self.assertFalse(local.exists())
                rows = [json.loads(line) for line in sweep.read_text().splitlines()]
                self.assertEqual(rows[-1]["removed_bytes"], 1100000)
                if seconds == 600:
                    self.assertTrue((self.store / ".last-budget-check").exists())
                else:
                    self.assertEqual(rows[-2]["busy_projects"], 1)
                before = sweep.stat().st_mtime_ns
                self.register(name)
                self.assertEqual(before, sweep.stat().st_mtime_ns)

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

    def test_failed_gc_does_not_change_build_result_or_remove_local(self):
        local = self.register("demo")
        payload(local, 1100000)
        # A directory at the reset marker prevents an atomic file replacement.
        marker = local.parent / ".last-reset"
        marker.mkdir()
        self.env.update(ZCACHE_AUTO_GC="always", ZCACHE_MAX_MIB="1")
        out = self.cli("build", cwd=self.base / "demo")
        self.assertIn("automatic GC skipped", out)
        self.assertTrue(local.exists() and marker.is_dir())
        marker.rmdir()
        self.cli("build", cwd=self.base / "demo")
        self.assertFalse(local.exists())

    def test_vanished_directory_has_no_special_expiry_rule(self):
        missing = self.register("tmp.Abc12345")
        other = self.register("project")
        (self.base / "tmp.Abc12345").rmdir()
        for local in [missing, other]:
            payload(local, 700000)
        self.env.update(ZCACHE_MAX_MIB="1")
        age(missing.parent, 2 * 3600)
        self.cli("gc", "--apply")
        self.assertTrue(missing.exists() and other.exists())
        age(missing.parent, 6 * 3600)
        self.cli("gc", "--apply")
        self.assertFalse(missing.exists())
        self.assertTrue(other.exists())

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
        payload(local, 1200000)
        self.cli("build", cwd=self.base / "demo")
        self.assertFalse(local.exists())
        raw = stamp.read_bytes()
        row = json.loads(raw)
        self.assertEqual(row["removed_bytes"], 1200000)
        self.assertEqual(row["before_bytes"] - row["after_bytes"], 1200000)
        self.assertEqual(row["budget_bytes"], 1024**2)
        self.assertEqual(row["busy_projects"], 0)
        self.assertEqual(row["metrics"]["oversized"], 1)
        self.assertGreaterEqual(row["metrics"]["elapsed_ms"], 0)
        self.assertIn("Removed 1.1 MiB", self.cli("stats"))
        self.assertIn("1 oversized", self.cli("stats"))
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
        legacy["metrics"] = {"generation_bytes": 1200000}
        stamp.write_text(json.dumps(legacy) + "\n")
        self.assertIn("Removed 1.1 MiB", self.cli("stats"))
        del legacy["metrics"]
        stamp.write_text(json.dumps(legacy) + "\n")
        self.assertIn("Removed 1.1 MiB", self.cli("stats"))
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

    def test_adoption_and_restore_preserve_scratch(self):
        repo, cache = self.existing()
        obj = self.scratch_object(cache, seconds=5400)
        fingerprint = (obj.stat().st_ino, obj.read_bytes(), obj.stat().st_mtime_ns)
        self.assertIn("temporary object", self.cli("adopt", cwd=repo))
        self.assertFalse(self.store.exists())
        self.cli("adopt", "--apply", cwd=repo)
        local = next(self.store.glob("*/local"))
        moved = local / obj.relative_to(cache)
        self.assertEqual(fingerprint, (moved.stat().st_ino, moved.read_bytes(), moved.stat().st_mtime_ns))
        self.assertIn("within budget", self.cli("gc", "--explain", "--apply"))
        self.cli("restore", "--apply", cwd=repo)
        self.assertEqual(fingerprint, (obj.stat().st_ino, obj.read_bytes(), obj.stat().st_mtime_ns))
        self.cli("adopt", "--apply", cwd=repo)
        age(moved, 2 * DAY)
        self.assertNotIn("Would remove", self.cli("gc"))
        self.assertTrue(moved.exists())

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
        self.assertFalse((local / ".zig-cache-history-v1").exists())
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
        self.assertIn("within budget", self.cli("gc", "--explain"))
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
        del self.env["ZCACHE_MIN_FREE_MIB"]
        self.assertIn("automatic reserve (2%, max 2048 MiB)", self.cli("doctor"))
        self.env["ZCACHE_MIN_FREE_MIB"] = "0"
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
            self.assertIn("used within 6h", preview)
            self.assertIn("Estimated remaining shortfall", preview)
            self.assertEqual(preview.count("Would remove"), 1)
            self.assertTrue(cold.exists())
            result = self.cli("gc", "--apply", **high)
            self.assertIn("After GC. Managed volume", result)
            self.assertFalse(cold.exists())
            self.assertTrue(locked.exists() and recent.exists())
        finally:
            os.close(fd)

    def test_sparse_cache_does_not_satisfy_a_real_disk_shortfall(self):
        # A sparse 9.7 GB project has a large logical size but frees very
        # few actual blocks. Only the preview may stop after this project.
        old, idle, recent = [self.register(n) for n in ("large", "idle", "recent")]
        payload(old, 9_700_000_000)
        payload(idle, 4096)
        payload(recent, 4096)
        age(old.parent, DAY)
        age(idle.parent, 7 * 3600)
        available = shutil.disk_usage(self.store).free // 1024**2
        env = dict(ZCACHE_MAX_MIB="16384", ZCACHE_MIN_FREE_MIB=str(available + 4096))
        preview = self.cli("gc", "--explain", **env)
        self.assertEqual(preview.count("Would remove"), 1)
        self.assertTrue(old.exists() and idle.exists() and recent.exists())
        result = self.cli("gc", "--apply", **env)
        self.assertFalse(old.exists() or idle.exists())
        self.assertTrue(recent.exists())
        self.assertIn("shortfall", result.split("After GC.")[-1])

    def test_oversized_caches_from_other_zig_versions_use_the_same_budget(self):
        self.stub.write_text(self.stub.read_text().replace("0.17.1", "0.16.0"))
        local = self.register("large")
        payload(local, 9_700_000_000)
        self.stub.write_text(self.stub.read_text().replace("0.16.0", "0.17.1"))
        current = self.register("large")
        self.assertNotEqual(local, current)
        self.assertIn("Zig versions: 2", self.cli("stats"))
        self.cli("build", cwd=self.base / "large", ZCACHE_AUTO_GC="always")
        self.assertFalse(local.exists())
        self.assertTrue(current.exists())
        row = json.loads((self.store / ".last-gc").read_text().splitlines()[-1])
        self.assertEqual(row["removed_bytes"], 9_700_000_000)
        self.assertEqual(row["metrics"]["oversized"], 1)

    def test_crash_recovery_never_touches_a_busy_project(self):
        local = self.register("active")
        trash = local.rename(local.parent / ".removing")
        write_index(local.parent / ".last-reset", str(trash.stat().st_ino).encode())
        self.register("active")
        payload(local, 1100000)
        fd = os.open(local.parent, os.O_RDONLY)
        try:
            fcntl.flock(fd, fcntl.LOCK_SH)
            self.cli("gc", "--apply", ZCACHE_MIN_FREE_MIB="1073741824")
            self.assertTrue(local.exists() and trash.exists())
        finally:
            os.close(fd)
        self.cli("gc", "--apply", ZCACHE_MIN_FREE_MIB="1073741824")
        self.assertFalse(trash.exists())
        self.assertTrue(local.exists())

    def test_pressure_shortens_only_the_successful_build_cooldown(self):
        cold, recent = [self.register(n) for n in ("cold", "recent")]
        (cold / "data").write_text("old")
        payload(recent, 250_000)
        age(cold.parent, 2 * DAY)
        self.env["ZCACHE_MIN_FREE_MIB"] = "1073741824"
        self.register("recent")
        self.assertTrue(cold.exists() and recent.exists())
        age(self.store / ".last-gc", 600)
        self.cli("build", cwd=self.base / "recent", STATUS="23", status=23)
        self.assertTrue(cold.exists() and recent.exists())
        self.register("recent")
        self.assertFalse(cold.exists())
        self.assertTrue(recent.exists())

    def test_partial_inspection_reports_unknown_bytes(self):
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
        cache = self.base / "project/.zig-cache"
        local.rename(cache)
        out = self.cli("inspect", "project", str(cache), "project/.zig-cache")
        self.assertIn("1 cache, 3.0 MiB total", out)
        self.assertIn("2.0 MiB referenced, 1.0 MiB unknown", out)
        self.assertNotIn("unreferenced", out)
        self.assertIn("100.0%", out)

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
        self.assertFalse(history.exists())
        (self.store / ".last-gc").unlink()
        self.assertIn("unknown build step", trace("bogus", status=1))
        (repo / "src/main.zig").write_text("invalid syntax")
        self.assertIn("error:", trace(status=1))
        (repo / "build.zig").write_text("invalid syntax")
        self.assertIn("error:", trace(status=1))
        self.assertEqual(before, usage.read_bytes())
        self.assertFalse(history.exists())
        self.assertFalse((self.store / ".last-gc").exists())

    def test_trace_shared_checkout_stats_do_not_pin_projects(self):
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
        self.assertNotIn("Would remove", self.cli("gc"))
        self.assertEqual(before, usage.read_bytes())
        for key in (first, second, third):
            self.assertFalse((local / "o" / key).exists())
        self.assertTrue((local / "o" / fourth).exists())
        payload(local, 3 * 1024**2)
        self.cli("gc", "--apply", ZCACHE_MAX_MIB="1")
        self.assertFalse(local.exists())

    def test_orphan_output_pruning_protects_live_empty_and_links_and_avoids_lru_eviction(self):
        other, active = [self.register(n) for n in ("other", "active")]
        payload(other, 700_000)
        age(other.parent, 8 * 3600)
        # Complete no-input manifest h/a..a protects o/a..a; 0-byte h/b..b protects o/b..b.
        (active / "h").mkdir()
        (active / "h" / ("a" * 32)).write_bytes(b"\0")
        (active / "h" / ("b" * 32)).touch()
        live = active / "o" / ("a" * 32)
        empty_key = active / "o" / ("b" * 32)
        orphan = active / "o" / ("c" * 32)
        linked = active / "o" / ("d" * 32)
        for d in (live, empty_key, orphan, linked):
            d.mkdir(parents=True)
        payload(live, 200_000)
        payload(empty_key, 10_000)
        payload(orphan, 700_000)
        outside = self.base / "outside"
        outside.mkdir()
        sentinel = outside / "keep"
        sentinel.touch()
        (linked / "escape").symlink_to(sentinel)
        self.env["ZCACHE_MAX_MIB"] = "1"
        preview = self.cli("gc", "--explain")
        self.assertIn(f"Would prune o/{'c' * 32}", preview)
        self.assertIn(f"Keep o/{'d' * 32}", preview)
        self.assertNotIn("Would remove", preview)
        self.assertTrue(orphan.exists() and other.exists())
        result = self.cli("gc", "--apply", "--explain")
        self.assertIn("Pruned", result)
        self.assertNotIn("Removed ", result)
        self.assertFalse(orphan.exists())
        self.assertTrue(live.exists() and empty_key.exists() and linked.exists())
        self.assertTrue(sentinel.exists() and other.exists())

    def test_repeated_builds_prune_superseded_outputs_and_stay_warm(self):
        repo = self.base / "edits"
        repo.mkdir()
        subprocess.run(["zig", "init"], cwd=repo, env=self.env, check=True, capture_output=True)
        src = repo / "src/main.zig"
        seen = []
        for tag in ("one", "two", "three"):
            src.write_text('pub fn main() void { @import("std").debug.print("' + tag + '", .{}); }\n')
            self.cli("build", cwd=repo, real=True)
            local = next(self.store.glob("*/local"))
            exes = [p.parent.name for p in (local / "o").glob("*/edits")]
            self.assertEqual(len(exes), 1)
            seen.append(exes[0])
        self.assertEqual(len(set(seen)), 3)
        self.assertRegex(self.cli("build", "--summary", "all", cwd=repo, real=True), r"compile exe edits .*cached")

    def test_oversized_project_trims_oldest_manifests_before_whole_reset(self):
        repo = self.base / "modes"
        repo.mkdir()
        subprocess.run(["zig", "init"], cwd=repo, env=self.env, check=True, capture_output=True)
        self.cli("build", cwd=repo, real=True)
        local = next(self.store.glob("*/local"))
        # Age the Debug build's manifests so ReleaseSmall becomes the newest wave.
        for mf in (local / "h").iterdir():
            if mf.name != "timestamp":
                age(mf, 600)
        debug_exe = next((local / "o").glob("*/modes")).parent
        self.cli("build", "-Doptimize=ReleaseSmall", cwd=repo, real=True)
        release_exe = next(p.parent for p in (local / "o").glob("*/modes") if p.parent != debug_exe)
        # Inflate the old Debug output so the project exceeds a 20 MiB budget
        # (cold build is ~16-17 MiB, below the 20 MiB cap).
        payload(debug_exe, 20 * 1024**2)
        preview = self.cli("gc", "--explain", ZCACHE_MAX_MIB="20")
        self.assertIn("Would trim", preview)
        self.assertNotIn("Would remove", preview)
        self.assertTrue(debug_exe.exists() and release_exe.exists())
        result = self.cli("gc", "--apply", "--explain", ZCACHE_MAX_MIB="20")
        self.assertIn("Trimmed", result)
        self.assertTrue(local.exists())
        self.assertFalse(debug_exe.exists())
        self.assertTrue(release_exe.exists())
        self.assertRegex(
            self.cli("build", "-Doptimize=ReleaseSmall", "--summary", "all", cwd=repo, real=True),
            r"compile exe modes .*cached",
        )

    def test_zir_watermark_trim_protects_recent_and_referenced(self):
        local = self.register("zirproj")
        (local / "h").mkdir()
        (local / "z").mkdir()
        # Reference one old ZIR file literally from h/.
        ref_key = "b" * 32
        (local / "h" / ("f" * 32)).write_bytes(b"\0z/" + ref_key.encode() + b"\0")
        pad = 128 * 1024
        header = struct.pack("=4I4Q", 1, 1 + pad, 9, 0, 42, 30, 100, 0)
        valid = header + struct.pack("=BIHHB", 253, 2, 0, 0, 0) + bytes(pad) + struct.pack("=9I", *([0] * 9))
        # Verify byte offset matches zir_gc.validHeader formula:
        # 48 (Header) + 1 * (1 + 8) + (1 + pad) + 9 * 4
        assert len(valid) == 48 + 9 + (1 + pad) + 36
        old = local / "z" / ("a" * 32)
        second_old = local / "z" / ("c" * 32)
        referenced = local / "z" / ref_key
        recent = local / "z" / ("d" * 32)
        bad = local / "z" / ("e" * 32)
        for path in (old, second_old, referenced, recent):
            path.write_bytes(valid)
        bad.write_bytes(b"not-a-zir-file")
        for path, secs in ((old, 3 * 3600), (second_old, 2 * 3600), (referenced, 3 * 3600), (recent, 600), (bad, 3 * 3600)):
            age(path, secs)
        # 1 MiB budget => 256 KiB z/ soft cap (192 KiB target).
        preview = self.cli("gc", "--explain", ZCACHE_MAX_MIB="1")
        self.assertIn("Would trim", preview)
        self.assertIn("old ZIR", preview)
        self.assertTrue(old.exists() and second_old.exists())
        result = self.cli("gc", "--apply", "--explain", ZCACHE_MAX_MIB="1")
        self.assertIn("Trimmed", result)
        self.assertIn("old ZIR", result)
        self.assertFalse(old.exists())
        self.assertFalse(second_old.exists())
        self.assertTrue(referenced.exists() and recent.exists() and bad.exists())

    def test_post_build_trim_respects_cooldown_and_breaches_hard_ceiling(self):
        repo = self.base / "burst"
        repo.mkdir()
        subprocess.run(["zig", "init"], cwd=repo, env=self.env, check=True, capture_output=True)
        self.env["ZCACHE_MAX_MIB"] = "20"
        self.cli("build", cwd=repo, real=True)
        local = next(self.store.glob("*/local"))
        for mf in (local / "h").iterdir():
            if mf.name != "timestamp":
                age(mf, 600)
        debug_exe = next((local / "o").glob("*/burst")).parent
        self.cli("build", "-Doptimize=ReleaseSmall", cwd=repo, real=True)
        release_exe = next(p.parent for p in (local / "o").glob("*/burst") if p.parent != debug_exe)
        # Ensure the 5-minute automatic sweep stays idle so only pruneProject runs.
        (self.store / ".last-gc").touch()
        (local.parent / ".last-trim").touch()
        # Slightly over cap (<= 1.5x): 60s cooldown defers trimming.
        payload(debug_exe, 10 * 1024**2)
        self.cli("build", "-Doptimize=ReleaseSmall", cwd=repo, real=True)
        self.assertTrue(debug_exe.exists() and release_exe.exists())
        # Over 1.5x cap: breaches 60s cooldown and trims immediately.
        payload(debug_exe, 25 * 1024**2)
        out = self.cli("build", "-Doptimize=ReleaseSmall", "--summary", "all", cwd=repo, real=True)
        self.assertRegex(out, r"compile exe burst .*cached")
        self.assertFalse(debug_exe.exists())
        self.assertTrue(release_exe.exists())

    def test_real_build_worktree_reset_and_warm_rebuild(self):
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
        self.assertFalse((local / ".zig-cache-history-v1").exists())
        payload(local, 4 * 1024**2)
        self.assertIn("Would remove", self.cli("gc"))
        self.cli("gc", "--apply")
        self.assertFalse(local.exists())
        self.assertTrue((repo / "zig-out/bin/demo").exists())
        build(other, b"second")
        self.assertTrue(local.is_dir())
        self.assertRegex(build(other, b"second"), r"compile exe demo .*cached")
        build(repo, b"first")

    def test_nested_build_and_lock_descriptor_isolation(self):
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


if __name__ == "__main__":
    unittest.main(verbosity=2)
