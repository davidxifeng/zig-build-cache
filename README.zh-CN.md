# zig-build-cache

[English](README.md) · [MIT 许可证](LICENSE)

多个 Zig 项目共用一份磁盘预算。可以直接运行 `zig-cache build`，也可以[全局启用托管缓存](#全局启用托管缓存)后继续用 `zig build`。工具集中管理本地缓存，在匹配的 Zig 版本下自动清理被新代码替换的旧 `o/<哈希>` 产物，并在超预算或过期时按项目整体回收缓存。安装目录仍由 Zig 控制，默认是 `zig-out`。

单个 Zig 原生可执行文件，无后台服务。已在 Apple Silicon 和 Zig 0.17.1 上测试，CI 另包含 Linux。

## 安装与使用

### macOS 安装

在 macOS 14 及以上版本，通过 [Homebrew tap](https://github.com/davidxifeng/homebrew-tap) 安装。通用二进制同时支持 Apple Silicon 和 Intel。

```sh
brew install davidxifeng/tap/zig-cache
zig-cache doctor
```

Homebrew 负责安装 Zig 依赖并管理 `zig-cache`。安装过程不修改 shell、项目或缓存。更新用 `brew upgrade davidxifeng/tap/zig-cache`。卸载时先移除已启用的全局入口，再运行 `brew uninstall zig-cache`。卸载后缓存仍会保留。

用 `type -a zig-cache` 检查旧副本。项目脚本可调用 `$(brew --prefix)/bin/zig-cache`，也可以将原有入口指向这个稳定路径。不要固定到带版本号的 Cellar 目录。使用 `mise` 时，在项目中用 `mise exec -- zig-cache doctor .` 确认实际版本和缓存路径。

整项目回收与 Zig 的清单格式无关。自动清理过时的本地 `o/` 产物、接管、追踪和手动全局回收需要 Zig 0.17.1。用 `doctor` 查看清单分析是否可用。可以用 `ZCACHE_ZIG` 指向匹配版本的编译器绝对路径。

### 从源码构建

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

项目已有缓存时，先阅读[接管项目已有的缓存](#接管项目已有的缓存)。新项目可以直接在项目目录运行以下命令。

```sh
zig-cache build
zig-cache build test
zig-cache stats       # 各托管项目的大小和闲置时间
zig-cache gc --explain  # 预览并解释原因
zig-cache gc --apply  # 立即按同一策略执行回收
```

### 全局启用托管缓存

想让终端、脚本和编辑器里的 `zig build` 都走托管缓存，可以为当前用户安装一个名为 `zig` 的启动脚本。先确认 `zig` 和 `zig-cache` 都在 PATH 中。在没有项目级工具链覆盖的目录运行一次即可。以下命令从本仓库根目录执行，兼容已安装的 `zig-cache 0.17.0`。

```sh
scripts/zig-cache-shim install
scripts/zig-cache-shim status
type -a zig
zig build
zig-cache stats
```

默认写入 `~/.local/bin/zig`。该目录须排在原生 Zig 之前。也可以给安装、检查和卸载命令加上同一个 `--dir "$HOME/.bin"`，选择 PATH 中已有的目录。若提示 `Inactive`，请检查 PATH 顺序。旧终端可能需要执行 `rehash`（Zsh）或 `hash -r`（Bash）。如果安装包自带 `zig-cache-shim`，可以直接用这个命令代替 `scripts/zig-cache-shim`。

脚本记录安装时两个可执行文件的绝对路径，保留 Homebrew 的稳定链接。每次调用都将参数交给 `zig-cache zig`，并用 `ZCACHE_ZIG` 指定真实编译器，避免递归。可以显式设置 `ZCACHE_ZIG` 选择其他编译器。构建、测试和运行命令使用现有托管规则，`--cache-dir` 和 `ZIG_LOCAL_CACHE_DIR` 仍然优先。`zig init`、`zig fmt`、`zig version` 等由 Zig 处理。

安装器不会覆盖已有的编译器或符号链接，也不改 shell 配置、项目和旧缓存。写死编译器路径的工具、优先级更高的别名或项目工具链仍用原来的入口。编辑器若不继承此 PATH，可把全局 Zig 路径设为脚本的绝对路径。临时绕过时使用 `status` 显示的编译器路径，例如 `/opt/homebrew/bin/zig build`。

卸载 `zig-cache` 或更换安装路径前，先运行 `scripts/zig-cache-shim uninstall` 移除入口。原生 Zig 随即重新由 PATH 选中。缓存保留。

### 只在当前终端使用 `zig build`

在当前终端选择对应的命令。只想查看将要执行的脚本时，可先运行 `zig-cache init zsh` 或 `zig-cache init bash`。

```sh
eval "$(zig-cache init zsh)"    # Zsh
# eval "$(zig-cache init bash)" # Bash

zig build
zig build test
zig-cache stats
```

这会在当前 shell 中定义一个 `zig` 函数，其他终端、编辑器和独立运行的脚本不受影响。函数按原样传递参数，`zig init`、`zig fmt` 和 `zig version` 等命令仍交给编译器。已有同名别名或函数时会提示并保留原设置。若此前使用本项目推荐的别名，可以先执行 `unalias zig`。

用 `command zig build` 临时绕过函数。用 `unset -f zig` 移除本次添加的函数。想长期启用，可将对应的 `eval` 命令放到 `~/.zshrc` 或 `~/.bashrc` 设置 PATH 的位置之后。工具不会修改这些文件。已经安装上面的全局入口时无需再定义函数，`command zig` 仍会走 PATH 中的入口。

**默认保留旧缓存。** 未执行接管时，首次托管构建要重新生成本地缓存，短期占用可能升高。常规回收不会处理项目里的 `.zig-cache`、Zig 全局缓存、下载的依赖或 `zig-out`。使用 `std.testing.tmpDir` 的测试仍可能留下空的 `.zig-cache/tmp`。

### 查看项目缓存与全局缓存

从 0.14.0 开始，工具默认把两类缓存放在同一目录下。

```text
~/.cache/zig/
├── global/                              Zig 共享的全局缓存
└── projects/v1/
    ├── my-app-<哈希>/local/             项目构建缓存
    └── my-library-<哈希>/local/
```

用 `zig-cache doctor` 查看实际路径，用 `zig-cache stats --global` 分别统计两类缓存。目录名前缀取自项目名，哈希区分路径和 Zig 版本。共享 worktree 时使用公共仓库名或子包名。

设置了 `XDG_CACHE_HOME` 时，工具用它代替 `~/.cache`。`ZCACHE_HOME` 和 `ZIG_GLOBAL_CACHE_DIR` 可以分别覆盖两个默认路径。请留意 `.mise.local.toml` 等项目配置里的旧路径。通过工具启动的所有 Zig 命令都会收到全局缓存路径，包括 `zig-cache zig env`。直接调用原生 Zig 时仍沿用编译器自己的设置。

**升级后首次构建可能较慢。** 工具不会迁移或删除旧项目目录和原全局缓存。若自行清理旧文件，请保留 `~/.cache/zig/` 下新的 `global/` 和 `projects/`。

### 避免首次构建产生第二份缓存

```sh
export ZCACHE_EXISTING=preserve
zig-cache doctor ~/work/apps/example
zig-cache doctor                      # 当前项目
zig-cache build
```

`doctor [目录]` 按项目目录、Zig 版本及 worktree 配置查找缓存，显示原生和托管目录、逻辑容量及默认构建方式。它不注册项目，也不会刷新最后使用时间。项目内的子目录使用最近的 `build.zig`。两份缓存同时存在时会提示，内容可能不同，工具不会合并或移除原生目录。

默认 `managed` 保持原有行为。可选的 `preserve` 允许逐个项目接入。它同样适用于通过 shell 函数调用的 `zig build`、`zig test` 和其他支持的命令。

- 当前项目有非空的原生 `.zig-cache` 且没有对应托管目录时，直接运行原生 Zig，沿用编译器自己的缓存规则，不登记项目、不触发自动回收。此时 `trace` 会提示先接管。
- 新项目和只有空目录或零字节文件的缓存正常托管。接管后或已有托管目录时优先使用托管目录，即使编辑器再次创建 `.zig-cache`。整项回收或还原后会重新判断。
- 需要迁移时先停止构建，预览 `zig-cache adopt`。也可用 `ZCACHE_EXISTING=managed zig-cache build` 临时选择托管。显式的 `--cache-dir` 和 `ZIG_LOCAL_CACHE_DIR` 始终优先。

## 接管项目已有的缓存

如果项目里已有可信、可以重新生成的 `.zig-cache`，请在**首次托管构建之前**接管。先停止可能写入该缓存的 Zig 构建、监听进程和编辑器任务。原生工具可以在本工具的锁之外启动新任务。

```sh
zig-cache adopt                  # 预览移动路径和容量
zig-cache adopt --apply          # 执行接管
zig-cache build --summary all    # 查看 Zig 实际复用了哪些步骤
zig-cache stats
```

也可以指定一个项目目录，例如 `zig-cache adopt ./native-zig`。目录中必须有普通文件 `build.zig`。建议使用生成该缓存时的 Zig 版本。工具会检查当前编译器版本、缓存结构及二进制清单，无法确认每个文件由哪个编译器生成。

- 同一文件系统内直接移动目录，保留原有文件，无需复制一份缓存。Zig 自行决定复用哪些产物。两个命令均默认预览，不支持跨文件系统移动、合并缓存或覆盖已有目标。
- 遇到链接、未知目录结构、近期写入或无法识别的临时文件、被锁定的清单或找不到匹配产物时，接管会停止。有效清单与空清单并存时，接管会提示空清单数量并原样保留文件。
- 接管本身不运行回收。接管后的目录适用普通回收策略，包括闲置过期和整项回收。后续请用 `zig-cache build` 或 `zig-cache trace`。原路径不会留下符号链接，原生 Zig、编辑器和测试可能重新创建独立的 `.zig-cache`。
- 要把**当前仍保留的缓存**移回原项目，先运行 `zig-cache restore` 预览，再执行 `zig-cache restore --apply`。请保持编译器、托管目录和 worktree 设置一致。还原会移除追踪索引和旧版本留下的索引，无法找回此前已被回收的文件。如果项目中已出现新的 `.zig-cache`，还原会停止并保留两边的目录。
- 共享 Git worktree 缓存时，接管和还原都会影响共享目录。只有最初执行接管的工作目录可以还原。缓存被整体回收后重新构建，不会继承原来的接管记录。

### 批量接管多个项目

```sh
zig-cache adopt --all ~/work/apps ~/work/libs          # 预览
zig-cache adopt --all ~/work/apps ~/work/libs --apply  # 逐项目执行
zig-cache restore ~/work/apps/example                  # 预览还原单个项目
```

未指定扫描路径时，`--all` 默认扫描当前目录。它与 `inspect` 共用递归扫描规则，包含嵌套项目，跳过符号链接，重叠路径只计算一次。请只指定可信的目录，并先停止构建。工具会在全部扫描完成后才开始移动。如果两个 worktree 指向同一托管目录，两者都会暂缓，可单独执行 `adopt` 选择其中一个。

每个项目独立检查、移动。空缓存和缺少普通文件 `build.zig` 的目录记为 `Skipped`。忙碌、结构异常或目标冲突的缓存留在原处，记为 `Blocked`。汇总显示本批可接管或已接管的容量。如果仅本批缓存就超过 `ZCACHE_MAX_MIB`，工具会提示超出量。已有托管缓存也占用这份预算。接管本身不会触发回收。

预览完成后返回 0，即使部分项目暂缓也会列出原因。加上 `--apply` 后，返回 2 表示至少一个项目暂缓。已经接管的项目保持托管状态，解决问题后可以重新执行，处理余下缓存。返回 1 表示命令或扫描出错。还原时逐项目使用 `restore`。

### 临时编译产物

接管会原样保留可识别的临时文件。若 `tmp/` 非空，其中每项都必须是以 16 位小写十六进制数命名的目录，且仅含一个具有受支持的 Mach-O 或 ELF 对象文件头的 `*_zcu.o` 普通文件。目录和文件均须至少一小时未修改。遇到锁冲突、额外文件、链接或未知结构时，该项目会暂缓接管。原生构建可能不遵守工具的锁，执行前请先停止写入。

接管后，临时文件随整个项目缓存一起回收。

## 找出占用最大的缓存

```sh
zig-cache inspect ~/work/apps ~/work/libs
zig-cache stats --global
zig-cache global
```

- `inspect` 按逻辑大小列出已有的 `.zig-cache` 和占比。多个扫描路径重叠时，同一实际缓存路径只计一次。遇到空清单时，只报告可读清单能确认的引用，剩余容量标为未知。扫描跳过符号链接、其他隐藏目录、`target`、`zig-out`、`zig-pkg` 和 `node_modules`。
- `stats` 按容量从大到小列出托管缓存，汇总最近 24 小时用过的项目和闲置更久的项目各占多少空间。忙碌项目单独显示估算大小和包含它们的估算总量。若无法取得共享锁或遍历期间文件发生变化，可能显示大小未知。估算值不参与占比和回收决策。共享同一缓存的 worktree 只计一次，同一项目使用不同 Zig 版本时分别统计。
- `global` 按目录列出 Zig 全局缓存的文件数、逻辑大小和至少 30 天未修改的容量。路径与工具启动的 Zig 一致，默认为 `~/.cache/zig/global`。扫描跳过符号链接，也不会创建缺失的目录。修改时间无法证明文件已经无用。全局缓存独立于托管预算和自动回收。`stats --global` 一次显示托管缓存和全局缓存两份报告。

### 核对共享产物与清单

```sh
zig-cache global objects
zig-cache global objects --explain
```

这两条命令只读。工具分别按当前二进制格式和以 `0` 开头的旧版文本格式，从清单名和文件摘要重算产物键。`--explain` 按容量从大到小列出 `o/<hash>` 目录、逻辑大小及匹配的清单名。只统计直属的 32 位小写十六进制目录。

| 分类 | 含义 |
| --- | --- |
| `paired` | 恰好匹配一份完整清单，且没有发现其他路径引用 |
| `referenced` | 同时是清单的输入键，或在清单路径中找到引用 |
| `shared` | 多份清单指向同一个产物键 |
| `unmatched` | 未找到对应清单，无法确认归属 |

空清单只保护同名键。遇到无法解析的非空清单会停止分析。匹配关系不能证明文件已经闲置，也无法覆盖项目外部的引用。

### 手动回收全局共享产物

```sh
zig-cache global gc --objects              # 默认预览 30 天未修改的共享产物
zig-cache global gc --objects --explain    # 逐个列出清单和保留原因
zig-cache global gc --objects --apply      # 停止所有 Zig 写入后再执行
```

`--objects` 单独选择 `o/`，不会同时清理 `z/`。仅在可信、专用的全局缓存中使用。**执行前先停止共享此目录的所有构建、ZLS 和编辑器任务。** 原生工具可以绕过锁。清理后首次构建可能会重新生成编译器运行库等产物。

- 必须只有一份完整清单指向该产物，且没有观察到来自全局清单的路径引用或同名输入键。清单、目录和所有文件均须达到 `--days N` 的修改年龄门槛。全局缓存中的使用时间无法精确追踪，其他项目可能仍会使用这些文件。
- 当前要求 Zig 0.17.1 及对应的内置模块。回收旧文本清单对应的产物还须检测到 `0.17.0-dev.1818+7051f8e73` 的内置模块。只处理可识别的目标文件、静态库，或与同名 `*_zcu.o` 成对的程序、静态库和 WebAssembly 模块。保留链接、嵌套目录及含额外文件的目录。
- 工具在执行前独占锁定全部清单。全局产物回收及项目接管会按需在当前进程内提高文件描述符软上限，不改变终端设置或硬上限。清单被占用、格式无法解析或文件描述符仍不足时停止。忙碌的单个产物会跳过。应用时先在原文件上清空对应清单并同步到磁盘，使后续构建识别为未命中，再删除已验证的文件和空目录。中断时已完成的操作不会回滚。
- `global gc --objects` 汇总只计产物的逻辑大小。不会清理下载包、其他清单或未匹配目录。普通 `gc` 和自动回收始终排除整个全局缓存。

### 手动清理全局编译中间文件

```sh
zig-cache global gc                      # 默认预览至少 30 天未修改的候选文件
zig-cache global gc --days 60 --explain  # 查看更长保留期下的逐文件判断
zig-cache global gc --days 60 --apply    # 停止所有 Zig 写入后，按相同条件重新检查并删除
```

`global` 和 `stats --global` 只统计容量。只有独立命令 `global gc --apply` 可以删除全局文件，普通 `gc --apply` 和 `ZCACHE_AUTO_GC=always` 都不会触发它。请只在可信、专用的全局缓存目录中使用，先停止共用此目录的构建、ZLS 和编辑器任务。原生工具可能不遵守这些锁。

- 未指定 `--objects` 时仅处理 `z/` 直属的 Zig 中间表示（ZIR）文件。保留下载依赖 `p/`、共享产物 `o/`、内置模块 `b/`、清单 `h/`、临时目录 `tmp/` 和其他文件。修改时间仅用来筛选候选，仍在使用的文件也可能很久没有修改。删除后 Zig 可以按需重新生成，首次编译可能变慢。
- `--days` 接受正整数。工具要求全局目录使用规范绝对路径，跳过符号链接和硬链接。它检查 32 位小写十六进制文件名、文件头、各段长度、根结构指令及其数据，保留无法识别的布局。当前编译器须为 Zig 0.17.1，且 `b/` 中须有对应版本的 `builtin.zig`。若同时检测到 `0.17.0-dev.1818+7051f8e73`，也会识别该开发版带有明确声明数量的旧根结构。版本标记不能证明单个文件的来源。
- 工具扫描二进制和旧版文本清单，保留清单同名键与能直接找到的 `z/<hash>` 引用。这项检查不能覆盖所有访问。清单忙碌时停止，单个 ZIR 文件忙碌时跳过。删除前持有文件独占锁，再核对目录与文件身份。若中途出现异常，已删除的文件不会回滚。
- `--explain` 列出达到年龄门槛的哈希文件及判断结果。预览与执行分别扫描，请保持两次的目录和参数相同。容量按文件逻辑大小统计，实际释放空间可能不同。

### 只回收需要的容量

```sh
zig-cache global gc --objects --reclaim-mib 32          # 预览共享产物
zig-cache global gc --objects --reclaim-mib 32 --apply  # 按相同目标重新检查并执行
zig-cache global gc --reclaim-mib 32                    # 单独预览 ZIR
```

`--reclaim-mib N` 是本次回收的目标，接受正整数。它保留 `--days` 门槛及所有保护条件。ZIR 按文件修改时间从早到晚处理，共享产物按目录和清单修改时间中较晚的一个排序。时间相同时按哈希排序。达到目标就停止，因此最后一个完整文件或产物目录可能使回收量略超目标。未检查的条目单独列出。容量不足时报告差额，仍保留受保护的条目。两类回收分别计算目标。省略该选项会处理所选类别中全部符合条件的条目。

## 托管项目的回收策略

**回收时先清理不再被引用的 `o/<哈希>` 旧产物，必要时再整体回收项目的 `local/`。** 该目录只应存放可以重新生成的文件。包括接管的缓存、共享 worktree 在内，下一次构建会按需重新生成缓存。项目源文件、`zig-out`、项目里的原生 `.zig-cache`、全局缓存和下载的依赖都在回收范围之外。

- **自动清理孤儿 `o/`、按最老清单裁剪与 `local/z/` 水位线清理（Zig 0.17.1）：** 只要未设置 `ZCACHE_AUTO_GC=off`，每次托管构建成功后会立即尝试持项目独占锁扫描该项目的 `h/` 清单，删除不再被任何清单引用的 `o/<哈希>` 目录，避免连续改代码编译时旧可执行文件和目标文件单调堆积；若清完后本项目仍超预算，还会触发最老清单裁剪（带 60 秒防抖，超过 `1.5×` 上限时突破防抖）与必要的 ZIR 裁剪。手动和自动 `gc` 会先对所有版本匹配的项目执行孤儿清理；若单个项目清完后仍超预算（例如多构建模式、多测试目标或上游代码生成路径变化导致 `h/` 累积大量历史清单），会按修改时间从老到新依次淘汰最旧的叶子 `h/` 清单及随之失活的 `o/` 产物，同时保护共享依赖和最近 60 秒内的新清单。随后若 `local/z/` 超过软上限（`min(预算 / 4, 512 MiB)`）或清单裁剪后项目仍超预算，会按修改时间从老到新清理至少 1 小时未动且经头部校验的 ZIR 文件（回落到软上限的 75%），跳过被 `h/` 引用、硬链接、符号链接或忙碌的文件。零字节空清单仍会保护同名输入键；含符号链接、硬链接或被占用的产物目录会跳过。其他 Zig 版本的缓存会自动跳过这些步骤，继续使用整项目回收。

```sh
zig-cache stats                  # 查看容量、忙碌项目及上次自动回收结果
zig-cache gc --explain           # 只读预览，包括保留和跳过的原因
zig-cache gc --apply --explain   # 重新检查并执行
```

| 情况 | 回收决定 |
| --- | --- |
| 正在构建，或无法核实目录归属 | 始终跳过。忙碌项目的估算大小不计入回收预算 |
| 闲置满 7 天 | 即使预算充足也回收 |
| 磁盘可用空间低于预留目标 | 从最久未用的项目开始回收至少闲置 6 小时的项目，即使总量在预算内也先释放；达到预留目标即停止 |
| 总量超过 `ZCACHE_MAX_MIB`（默认 2 GiB） | 从最久未用的项目开始回收，普通项目至少闲置 6 小时才参与。回到预算内即停止 |
| 单个项目自身超过总预算 | 版本匹配时先按最老叶子清单裁剪旧产物和溢出的 ZIR；若仍超预算，允许在释放构建锁后整体重置（普通冷却 1 小时；低磁盘空间或超过 2 倍预算时缩短为 15 分钟） |

**预算是软上限。** 工具会记录从新建空目录成功构建后的大小。若这一次构建就已达到预算，对于近期使用或仅剩的单个大项目，等它再增长超过一份预算才因自身超限重置。例如预算 2 GiB，冷构建 3 GiB，单项目超过 5 GiB 才触发重置。多个项目竞争空间或磁盘低于预留目标时，闲置满 6 小时的项目仍按最近使用时间排序回收。7 天过期始终优先。

构建持有项目共享锁。回收时先取得独占锁，核对 `owner`、目录名、最后使用时间和 `local/` 的身份，然后将 `local/` 原子重命名为 `.removing` 再删除。若中途退出，下次执行回收时会验证目录身份并继续。项目父目录和 `owner` 保留，确保后续构建使用同一个锁。

整项目回收无需调用 Zig，也不解析清单、可执行文件、源码和旧版代际记录。`ZCACHE_KEEP_GENERATIONS` 已停用。旧版索引随整个缓存一起删除，无需手动迁移。

### 为磁盘预留空间

默认预留托管缓存所在文件系统容量的 **2%，最多 2 GiB**。可用 `ZCACHE_MIN_FREE_MIB` 指定固定值，设为 `0` 关闭。只读预览按逻辑大小估算。实际回收时，若可用空间不足，每删除一个项目就用 `/bin/df -Pk` 重新测量，达到目标后停止低空间回收。最近 6 小时内使用过的项目保持受保护，除非单个项目自身超过 `ZCACHE_MAX_MIB` 且满足超限重置条件。读取失败时仍执行普通预算和过期策略。

```sh
ZCACHE_MIN_FREE_MIB=4096 zig-cache gc --explain
ZCACHE_MIN_FREE_MIB=0 zig-cache gc --explain
```

## 自动回收

默认 `ZCACHE_AUTO_GC=auto` 在首次成功托管构建后尝试完整回收。后续每小时检查过期项目，每 5 分钟检查预算和磁盘预留，到期后由下一次成功构建触发。检查发现空间不足会立即执行回收。若其他构建在本项目持锁期间完成了检查，释放锁后会尝试补查。没有后台任务。

```sh
ZCACHE_AUTO_GC=always zig-cache build  # 本次成功构建后立即尝试回收
ZCACHE_AUTO_GC=off zig-cache build     # 本次关闭自动回收
```

失败的构建不会触发回收。自动回收出错不改变构建退出码。手动 `gc` 使用相同的回收规则，随时可运行。默认路径 `~/.cache/zig/projects/v1/.last-gc` 按行保存最近 16 次自动回收的 JSON 记录，包含时间、耗时、前后容量、移除字节数、各原因的项目数和跳过统计。手动回收和只做预算检查时不改写该日志。

## 用 trace 实测构建产物

```sh
zig-cache trace
zig-cache trace test -Doptimize=Debug
zig-cache stats
```

`trace` 通过 `zig build --listen=-` 执行一次非交互构建。编译器须与编译本工具的 Zig 版本一致。交互步骤、`run`、多个步骤、监听模式或 `-D...` 以外的参数请使用 `zig-cache build`。协议模式下诊断信息可能较少。构建失败时不写样本。

成功时记录 Zig 报告的本地 `o/<hash>` 目录。`stats` 汇总最近 24 小时的产物目录数、工作目录数和单次峰值。`local/.zig-cache-usage-v1` 只提供统计，追踪样本不会改变回收决定。

## 配置

| 环境变量 | 默认值 | 说明 |
| --- | --- | --- |
| `ZCACHE_HOME` | `~/.cache/zig/projects` | 私有目录的绝对路径，实际缓存位于 `v1/<项目名>-<哈希>/local` |
| `ZIG_GLOBAL_CACHE_DIR` | `~/.cache/zig/global` | 工具启动的 Zig、全局统计和全局回收共用此目录 |
| `ZCACHE_EXISTING` | `managed` | 设为 `preserve` 可让尚未托管且已有原生缓存的项目继续用原生 Zig |
| `ZCACHE_AUTO_GC` | `auto` | `auto` 定期检查，`always` 每次成功构建都尝试回收，`off` 只允许手动回收 |
| `ZCACHE_MAX_MIB` | `2048` | 托管本地缓存的总预算，单位 MiB，必须为正整数 |
| `ZCACHE_MIN_FREE_MIB` | 容量的 2%，最多 2 GiB | 指定固定预留量，单位 MiB，0 表示关闭 |
| `ZCACHE_WORKTREES` | `0` | 设为 `1` 可在同一可信 Git 仓库的多个 worktree 间共享 |
| `ZCACHE_ZIG` | PATH 中的 `zig` | 可指定编译器的绝对路径 |

默认按 Zig 版本和项目路径隔离。优先使用 `--build-file` 所在目录，否则向上寻找最近的 `build.zig`，找不到时使用当前目录。启用共享后，使用 Git 公共目录和仓库内项目相对路径区分子包。不同 clone 相互独立。Zig 自行判定缓存命中，源码分歧时切换工作目录可能重新编译。

**请将托管缓存和 Zig 全局缓存放在互不包含的独立目录。** `doctor`、托管构建、接管和回收会检查实际路径，包括现有的符号链接和构建参数中的 `--global-cache-dir`。未创建的路径请避免在缺失目录后使用 `..`。发现重叠时，请先检查 `ZCACHE_HOME`、`ZIG_GLOBAL_CACHE_DIR` 和 `XDG_CACHE_HOME`。仍可用 `stats` 和 `global` 只读查看。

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

在 macOS 上运行 `scripts/homebrew.sh` 会生成通用二进制压缩包、校验文件和 `dist/zig-cache.rb`。将同一次打包的压缩包和校验文件上传到对应版本的 GitHub Release，然后将公式复制到 tap 的 `Formula/zig-cache.rb`。脚本不会推送更改。

项目受 [huacnlee/cargo](https://github.com/huacnlee/cargo) 的共享构建目录和自动回收机制启发。
