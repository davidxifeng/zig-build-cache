# zig-build-cache

[English](README.md) · [MIT 许可证](LICENSE)

多个 Zig 项目共用一份磁盘预算。使用 `zig-cache build` 构建，工具会将本地缓存集中管理，定期回收旧产物。安装目录仍由 Zig 控制，默认是 `zig-out`。

单个 Zig 原生可执行文件，无后台服务。已在 Apple Silicon 和 Zig 0.17.1 上测试，CI 另包含 Linux。

## 安装与使用

在仓库根目录用 Zig 0.17.1 编译。

```sh
zig build -Doptimize=ReleaseSmall --prefix "$HOME/.local"
export PATH="$HOME/.local/bin:$PATH"
zig-cache doctor
```

先到存放多个项目的目录做一次只读扫描。也可以同时指定多个目录。

```sh
zig-cache inspect .
```

在需要托管的 Zig 项目中运行以下命令。

```sh
zig-cache build
zig-cache build test
zig-cache stats       # 各托管项目的大小和闲置时间
zig-cache gc          # 仅预览
zig-cache gc --apply  # 立即按同一策略执行回收
```

如果习惯直接敲 `zig build`，可以在 Bash 或 Zsh 的交互会话中执行 `alias zig='zig-cache zig'`，用 `unalias zig` 恢复。别把二进制文件重命名为 `zig`。直接调用编译器的 IDE、ZLS 和非交互脚本不受别名影响。

**旧缓存会保留。** 首次托管构建要重新生成本地缓存，短期占用可能升高。工具不会迁移或删除项目里的 `.zig-cache`、Zig 全局缓存、下载的依赖或 `zig-out`。使用 `std.testing.tmpDir` 的测试仍可能留下空的 `.zig-cache/tmp`。

## 回收策略

- 工具只为子进程设置 `ZIG_LOCAL_CACHE_DIR`，支持 `build`、`test`、`run`、`build-exe`、`build-lib`、`build-obj` 和 `test-obj`。已指定 `--cache-dir` 或 `ZIG_LOCAL_CACHE_DIR` 时直接调用原编译器。`--` 后的应用参数原样传递。
- 构建成功后至多每小时回收一次，空闲时不运行。构建失败时保留 Zig 退出码。手动 `gc` 不受一小时限制。
- 当前 Zig 版本与缓存匹配且为 0.17.x 时，调用 `zig cache-cat` 读取清单。只考虑没有匹配引用、含 `*_zcu.o` 且只有普通文件的 `o/<hash>` 目录。候选产物默认保留 24 小时，超预算时可提前回收。这种方法依赖清单格式，读取失败或清单缺失时跳过该项目的对象分析。
- 整个项目闲置满 7 天后回收托管的 `local/`，保留小型身份文件。仍超预算时，按上次使用时间从早到晚回收整个缓存。最近一小时使用过的项目不会被整体回收。
- 构建持有共享锁。回收跳过忙碌项目，在独占锁内重新确认最后使用时间。统计采用文件逻辑大小，实际释放的磁盘块可能不同。活跃项目、忙碌项目和仍被引用的产物可能使总量超过**软上限**。

`inspect` 会递归查找项目内的缓存，跳过符号链接、其他隐藏目录、`target`、`zig-out`、`zig-pkg` 和 `node_modules`。候选量仅供参考。`stats` 和 `gc` 只处理工具登记的缓存。

## 配置

| 环境变量 | 默认值 | 说明 |
| --- | --- | --- |
| `ZCACHE_HOME` | `~/.cache/zig-managed` | 私有目录的绝对路径，实际缓存位于 `v1/<key>/local` |
| `ZCACHE_MAX_MIB` | `2048` | 托管本地缓存的总预算，单位 MiB，必须为正整数 |
| `ZCACHE_WORKTREES` | `0` | 设为 `1` 可在同一可信 Git 仓库的多个 worktree 间共享 |
| `ZCACHE_ZIG` | PATH 中的 `zig` | 可指定编译器的绝对路径 |

默认按 Zig 版本和项目路径隔离。优先使用 `--build-file` 所在目录，否则向上寻找最近的 `build.zig`，找不到时使用当前目录。启用共享后，使用 Git 公共目录和仓库内项目相对路径区分子包。不同 clone 相互独立。Zig 自行判定缓存命中，源码分歧时切换工作目录可能重新编译。

请只用私有缓存目录和可信的构建脚本。锁只协调经过本工具启动的进程，不要让其他工具直接读写托管缓存。依赖固定 `.zig-cache` 路径的项目可以继续用原生 Zig。

## 开发与打包

```sh
zig fmt --check build.zig build.zig.zon src
zig build test
zig build -Doptimize=ReleaseSmall
python3 tests/integration.py
scripts/package.sh
```

集成测试使用 Python 3、Git 和真实 Zig，在临时目录验证 worktree 共享、源码改动、回收和再次构建。打包脚本将当前平台的压缩包和 SHA-256 校验文件写到 `dist/`，不会对外发布。

项目受 [huacnlee/cargo](https://github.com/huacnlee/cargo) 的共享构建目录和自动回收机制启发。
