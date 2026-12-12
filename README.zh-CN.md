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
zig-cache gc --explain  # 预览并解释原因
zig-cache gc --apply  # 立即按同一策略执行回收
```

如果习惯直接敲 `zig build`，可以在 Bash 或 Zsh 的交互会话中执行 `alias zig='zig-cache zig'`，用 `unalias zig` 恢复。别把二进制文件重命名为 `zig`。直接调用编译器的 IDE、ZLS 和非交互脚本不受别名影响。

**旧缓存会保留。** 首次托管构建要重新生成本地缓存，短期占用可能升高。工具不会迁移或删除项目里的 `.zig-cache`、Zig 全局缓存、下载的依赖或 `zig-out`。使用 `std.testing.tmpDir` 的测试仍可能留下空的 `.zig-cache/tmp`。

## 用 trace 实测构建产物

需要按项目动态控制占用时，可以把非交互构建的 `build` 换成 `trace`。

```sh
zig-cache trace                          # 默认构建步骤
zig-cache trace test -Doptimize=Debug    # 指定一个步骤
zig-cache stats
zig-cache gc --explain
```

每次调用通过 Zig 构建系统协议（`zig build --listen=-`）执行一次真实构建，要求编译器与编译本工具的 Zig 版本完全一致。协议需要占用标准输入和输出。交互步骤、`run`、多个步骤、监听模式和 `-D...` 以外的参数请继续用 `zig-cache build`。协议模式下 Zig 可能只提供部分诊断信息。构建步骤失败时返回非零状态，不会重试或写入样本。

成功后，`trace` 列出 Zig 报告的本地 `o/<hash>` 目录并去重。即使缓存命中，也能更新协议报告的产物的使用时间。时间戳代表构建报告这些产物的时间，无法覆盖编译器的每次文件读取，也无法区分命中和重新编译。普通构建仍只更新清单历史。

- `stats` 显示最近 24 小时内单次追踪构建的峰值。项目软预算取峰值的两倍，例如峰值 40 MiB 对应 80 MiB 预算。只有追踪过且仍在磁盘上的目录计入这份预算，同一目录只计一次。超出时可缩短已追踪旧产物的宽限期，仍须满足清单和代数检查。
- 每个工作目录分别保留 24 小时内最近一次非空追踪的产物，适用于 `ZCACHE_WORKTREES=1` 共享缓存。存在有效样本时，即使全局预算不足也不会整体回收该项目。连续 24 小时没有样本后恢复常规策略。
- `local/.zig-cache-usage-v1` 使用校验和与原子替换。相同样本再次出现时刷新时间。追踪数据不可读时，暂停单独回收对象和因超预算而整项回收，闲置 7 天的过期规则仍然生效。

## 回收策略

- 工具只为子进程设置 `ZIG_LOCAL_CACHE_DIR`，支持 `build`、`test`、`run`、`build-exe`、`build-lib`、`build-obj` 和 `test-obj`。已指定 `--cache-dir` 或 `ZIG_LOCAL_CACHE_DIR` 时直接调用原编译器。`--` 后的应用参数原样传递。
- 构建成功后至多每小时回收一次，空闲时不运行。构建失败时保留 Zig 退出码。手动 `gc` 不受一小时限制。
- 成功构建后，能取得项目独占锁的进程用 `std.Build.Cache` 直接读取 `h/` 下的二进制清单，按输入哈希记录产物变化。历史文件 `local/.zig-cache-history-v1` 使用校验和与原子替换。缓存命中不会增加代数，回收时无需调用 `zig cache-cat`。
- 只有确认同一输入已映射到另一个实际存在的产物，才考虑单独删除旧目录。保留当前引用、生成的依赖、没有替代记录的对象，以及每个输入最近两代不同产物（含当前版本）。只处理全部为普通文件的扁平目录。更旧的产物从**观察到被替代的时间**起保留 24 小时，超过预算时可提前回收。
- 二进制解析要求当前 Zig 与编译工具时的版本完全一致。遇到清单缺失、上锁、未写完、历史不一致或版本不兼容时，跳过对象级回收。从 0.1.0 升级后，从首次成功快照开始积累记录，没有历史的旧对象不会被单独删除。
- 整个项目闲置满 7 天后回收托管的 `local/`，保留小型身份文件。仍超预算时，按上次使用时间从早到晚回收整个缓存。最近一小时使用过的项目不会被整体回收。
- 构建持有共享锁。回收跳过忙碌项目，在独占锁内重新确认最后使用时间。统计采用文件逻辑大小，实际释放的磁盘块可能不同。活跃项目、忙碌项目和仍被引用的产物可能使总量超过**软上限**。

`inspect` 会递归查找项目内的缓存，跳过符号链接、其他隐藏目录、`target`、`zig-out`、`zig-pkg` 和 `node_modules`。它统计清单未引用的扁平对象目录，实际回收还需要历史证据。`stats` 和 `gc` 只处理工具登记的缓存。

### 如何读懂回收决定

假设同一任务依次产生 A、B、C。`gc --explain` 会显示 C 仍被引用，B 是保留的第 2 代，A 是第 3 代。预算充足时 A 有 24 小时宽限期，超预算时可以立即回收。重新构建 B 会将它提升为当前版本。历史反映观察到的替代关系，无法准确记录每个对象的访问时间。保留文件也无法保证 Zig 一定会复用它。

`gc --explain` 只做预览，附加 `--apply` 可以在执行时输出原因。整个项目的闲置过期和超预算回收单独判断，遵守上面的追踪保护规则。

## 配置

| 环境变量 | 默认值 | 说明 |
| --- | --- | --- |
| `ZCACHE_HOME` | `~/.cache/zig-managed` | 私有目录的绝对路径，实际缓存位于 `v1/<key>/local` |
| `ZCACHE_MAX_MIB` | `2048` | 托管本地缓存的总预算，单位 MiB，必须为正整数 |
| `ZCACHE_KEEP_GENERATIONS` | `2` | 每个输入保留的代数，含当前版本，必须为正整数 |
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
