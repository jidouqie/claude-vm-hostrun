# claude-vm-hostrun

让 Claude 在虚拟机里运行，环境干净、可以随时回滚；耗时、吃 CPU、占内存的任务通过 SSH 交给物理宿主机执行，没有虚拟化带来的性能损耗。工具、skill 和数据都放在宿主机上，所以虚拟机里的 Claude 可以像热插拔一样随时更换。

```
┌──────────────── 虚拟机（macOS）────────────────┐        ┌──────────── 物理宿主机（macOS）────────────┐
│ Claude Code / 插件 / MCP / 各种实验            │  SSH   │ 真正跑任务：构建、测试、渲染、推理、爬虫…  │
│ 读代码、改代码、git                           │ ─────▶ │ 所有任务都在 tmux 里：中断后还在，可以接回 │
│ hostrun：自动把当前目录换算成宿主机路径再下发   │        │ 环境变量和终端里一致                       │
│                                               │        │                                            │
│ /Volumes/My Shared Files/Home/…  ◀── 同一份文件 ──▶  ~/…（宿主机主目录）                         │
└───────────────────────────────────────────────┘        └────────────────────────────────────────────┘
```

在 Parallels Desktop（macOS 虚拟机 + macOS 宿主机，Apple 芯片）上开发和实测。UTM、Tart 等其他虚拟机软件见「常见问题」。

## 设计思想

一句话：**把 Claude 做成可以热插拔的大脑，把能力做成不动的身体。**

| | 大脑 | 身体 |
|---|---|---|
| 是什么 | Claude 应用本身，它的会话和记忆 | 命令行工具和它们的登录状态、skill、项目文件、算力 |
| 在哪里 | 虚拟机 | 宿主机 |
| 性质 | 可以随时丢弃、回滚、重建、更换 | 只有一份，长期保留 |

围绕这个划分，有七条原则。后面所有的设计都是从它们推出来的：

1. **按「丢了可不可惜」来划分，而不是按「谁在用」。** skill 是 Claude 在用，但它是资产，丢了可惜，所以放宿主机。虚拟机里只放随时可以重来的东西。
2. **每样东西只有一份正本。** 工具、skill、项目都只在宿主机上有一份。虚拟机里放的是通往它们的入口：转发命令、符号链接、共享目录。没有副本，就没有两边不一致的问题。
3. **用接口连接，不用复制同步。** `hostrun` 负责下发命令，转发命令让宿主机的工具像本地命令一样调用，链接让 Claude 读到宿主机上的 skill。试过「两边各放一份再同步」，那条路最脆弱，放弃了。
4. **接了什么，记在身体上。** 宿主机上有一份清单，记录链接了哪些 skill、建了哪些转发命令。新的大脑照着清单一次接上，这就是「热插拔」能成立的原因。
5. **行为写进文件，不靠记忆。** 规则、skill、SOP 都是文件。换一个 Claude，读到同样的文件，就有同样的行为。Claude 自己的记忆会随虚拟机丢失，所以重要的教训都写进了「踩过的坑」。
6. **Claude 自己操作身体。** 宿主机上能做的事，Claude 通过 `hostrun` 自己做，不把命令交给人去运行。只有输入密码、图形界面授权这类事才交给人。
7. **隔离的是环境，不是权限。** 这套方案让 Claude 的运行环境保持干净、可以更换，但它不是安全沙箱：大脑对身体有完整的操作权限。

这样得到的效果：

- **换大脑：** 新建一台虚拟机，装上 Claude，运行一次配置脚本，原来的工具、skill、项目全部接上。见 [NEW-VM.md](NEW-VM.md)。
- **多个大脑：** 几台虚拟机各跑一个 Claude，共用同一副身体。
- **大脑随便折腾：** 虚拟机弄乱了可以直接重建，身体不受影响。
- **不损失性能：** 重活都在物理机上原生执行。

## 解决的痛点

用 AI 编程助手久了，很容易卡在一个两难里：

1. **直接在真机上跑 Claude，环境会越来越乱。** Claude 会装各种全局工具、插件和 MCP 服务，改 shell 配置，试各种依赖版本。时间一长，真机上堆满来源不明的东西，出了问题也说不清是谁改的，更没法一键还原。
2. **把 Claude 关进虚拟机，环境干净了，性能却打了折扣。** 编译、跑测试、视频渲染、模型推理这些重活在虚拟机里明显更慢，内存也要和宿主机分着用。机器越好，浪费越明显。
3. **现有的隔离方案大多是二选一。** 要么让 Claude 和计算都在真机上跑（快但乱），要么都在虚拟机或容器里跑（干净但慢）。很少有方案把两者拆开。
4. **自己手动拆开也很麻烦。** 用 SSH 把命令发到宿主机，每次都要换算路径；非交互的 SSH 会话找不到 brew、node，环境变量也不全；任务一断线就丢；每台新虚拟机都要从头配一遍。

## 方案

把「Claude 在哪里运行」和「计算在哪里执行」拆开：

- **Claude 运行在虚拟机里。** Claude 本身、它的插件、MCP、配置和各种试验都只留在虚拟机里。弄乱了，回滚快照就行，物理机不受影响。
- **重活交给物理机执行。** 编译、测试、渲染、推理、装依赖这些耗时或吃资源的任务，通过 SSH 在物理机上原生执行，没有虚拟化损耗。
- **两边看到同一份文件。** 宿主机的主目录（或其中几个目录）共享进虚拟机。虚拟机里改的代码，物理机上直接能编译；物理机生成的产物，虚拟机里立刻能看到，不需要拷贝。
- **`hostrun` 把下发变成一条命令。** 它自动把虚拟机路径换算成宿主机路径（符号链接、Finder 替身都能识别），输出和退出码原样返回。
- **任务不会因为断线或超时丢掉。** 所有任务都跑在宿主机的 tmux 里，前台模式只是跟着看输出。本地被中断、Claude 的命令工具超时、SSH 断开，任务都继续运行，可以用 `hostrun --ls` 找到、用 `--attach` 接回输出和退出码。
- **可以用宿主机钥匙串里的登录状态（可选）。** 打开 `--keychain on` 后，任务用的 tmux 服务运行在宿主机的桌面登录会话里，`gh`、`lark-cli` 这类把凭据存在钥匙串里的工具，通过 `hostrun` 也能正常用。不需要保存或输入任何密码。
- **SSH 下的环境和终端里一致。** 配置时把宿主机终端里的 PATH 和环境变量（Homebrew 镜像、conda、LANG 等）存一份快照，通过 SSH 执行的命令也能用上。
- **工具和 skill 都装在宿主机上：只换大脑，身体不变。** 虚拟机里只留 Claude 自己。命令行工具装在宿主机，用 `hostrun --shim` 建转发命令；skill 放在宿主机的 skill 库，用 `hostrun --link-skill` 链接进虚拟机。宿主机上有一份清单，新虚拟机运行配置脚本时照着它一次接上全部 skill 和转发命令。
- **规则让 Claude 自己判断。** 配置脚本往虚拟机的 `~/.claude/CLAUDE.md` 写一小段核心规则（哪些操作交给宿主机、宿主机上的事自己做），并安装一个按需加载的 skill，里面是详细用法和排错。之后这台虚拟机上的每个 Claude 会话都会自动遵守。
- **新虚拟机可以一键复刻。** 运行一次 `setup-vm.sh` 就能配好，也可以把 `REPLICATE.md` 交给虚拟机里的 Claude，让它照着配。整个过程只有「把公钥装到宿主机」和「设置 umask」需要人手动操作。

| 目标 | 怎么实现 |
|---|---|
| Claude 运行环境干净 | Claude、它装的工具、插件、配置和试验都只留在虚拟机里，可以用快照随时回滚 |
| 不损失性能 | 重活通过 SSH 在物理机上原生执行 |
| 文件不用来回拷 | 共享目录，两边是同一份文件 |
| 断线、超时不丢任务 | 所有任务都在宿主机的 tmux 里，可以接回 |
| 环境一致 | PATH 和环境变量取自宿主机终端的快照 |
| 不弄乱宿主机已有配置 | 脚本只改动带 `claude-vm-hostrun` 标记的那一段，可以重复运行 |

## 和同类方案的区别

| 方案 | Claude 在哪里运行 | 重活在哪里执行 |
|---|---|---|
| 直接在真机上用 | 真机 | 真机 |
| [ClodPod](https://github.com/webcoyote/clodpod)、[isolagent](https://github.com/kipinasoftware/isolagent)、Docker Sandboxes 等 | 虚拟机或容器 | 虚拟机或容器（有虚拟化损耗） |
| [testvm](https://github.com/flaviocopes/testvm) 等 | 真机 | 真机编译，虚拟机只负责 UI 测试 |
| [remote-offload](https://github.com/MinhBienK2/remote-offload) | 任意 | 远程 SSH 主机（通用工具，不做共享路径换算） |
| **claude-vm-hostrun** | **虚拟机** | **物理宿主机，路径自动换算** |

## 边界（请先读）

这套方案隔离的是 **Claude 自己的运行环境**，并不是一个安全沙箱：

- 通过 `ssh host` 下发的命令，以宿主机登录用户的权限执行，能做的事情和你在宿主机上打开终端一样多。
- 共享进来的宿主机目录在虚拟机里是可读写的。共享整个主目录时，虚拟机也读得到 `~/.ssh`、`~/.aws` 这类凭据；想收窄的话只共享需要的目录，见「常见问题」。
- 所以，虚拟机里 Claude 的权限设置（auto 模式、允许清单）同样决定了它能对宿主机做什么。
- 打开钥匙串模式（`--keychain on`）后，`hostrun` 的任务能读宿主机钥匙串里不需要弹窗确认的凭据，权限和你在宿主机终端里一样。默认不打开。
- 虚拟机的快照救不了宿主机：Claude 在宿主机上做的改动是真实的，建议宿主机开着 Time Machine。

宿主机只会多出这些东西：tmux（Homebrew 安装）、`~/.zshenv` 里一段带标记的配置（PATH 和环境变量快照）、`~/.ssh/authorized_keys` 里每台虚拟机各一行公钥，以及 `~/.cache/vmjobs/` 任务日志目录。打开钥匙串模式时，还有 `~/Library/LaunchAgents/com.claude-vm-hostrun.tmux.plist` 和 `~/.config/claude-vm-hostrun/tmux.conf`。

环境变量快照会把你在 `~/.zshrc` 里导出的变量原样写进 `~/.zshenv`。如果其中有 API 密钥，它们会多出现在一个文件里（同一台机器、同一个用户）。

## 快速开始（新虚拟机）

前提：
1. 虚拟机能访问宿主机的 22 端口，并且把宿主机的主目录共享进了虚拟机。Parallels 的默认设置（共享网络 + 共享主目录）就满足。
2. 宿主机：「系统设置 → 通用 → 共享 → 远程登录」打开；点 ⓘ，勾选「允许远程用户完全磁盘访问」。

在虚拟机终端里运行（第一次运行会生成密钥，并告诉你怎么装公钥）：

```bash
bash "/Volumes/My Shared Files/Home/code/claude-vm-hostrun/scripts/setup-vm.sh"
```

照提示把公钥装到宿主机后，**再运行一次同一条命令**。第二次会完成剩下的所有步骤并自检。

最后，在虚拟机终端里运行下面这条命令（需要输入虚拟机的登录密码），然后重启虚拟机。原因见下面的「共享目录的文件权限」：

```bash
sudo launchctl config user umask 002
```

如果是让虚拟机里的 Claude 来配置，直接告诉它：

> 按 `/Volumes/My Shared Files/Home/code/claude-vm-hostrun/REPLICATE.md` 把这台虚拟机配好。

想让 `gh`、`lark-cli` 这类工具的登录状态在虚拟机里也能用（推荐，见下面的「钥匙串」）：

```bash
bash "/Volumes/My Shared Files/Home/code/claude-vm-hostrun/scripts/setup-vm.sh" --keychain on
```

以后宿主机 IP 变了、在宿主机上装了新工具或改了环境变量，重新运行一次 `setup-vm.sh` 就行。不带参数时它会沿用上一次的设置。

## 钥匙串

**问题：** 很多命令行工具把登录凭据存在 macOS 钥匙串里（`gh`、飞书 `lark-cli`、部分 git 凭据等）。钥匙串只对桌面登录会话开放，SSH 会话读不到，所以这些工具通过 SSH 调用时会显示「未登录」或 `keychain access blocked`。

**做法：** `setup-vm.sh --keychain on` 会在宿主机上装一个 LaunchAgent（`com.claude-vm-hostrun.tmux`），登录桌面后自动在桌面登录会话里启动任务用的 tmux 服务。`hostrun` 的所有任务（包括转发命令）都跑在这个服务里，所以能和宿主机终端一样读钥匙串。不需要保存或输入任何密码。

- 前提是宿主机有人登录着桌面。宿主机重启后、登录桌面之前，任务会退回到读不到钥匙串的状态，`hostrun` 会给出提醒。
- 直接用 `ssh host '…'` 运行的命令仍然读不到钥匙串；需要钥匙串的命令要走 `hostrun`。
- 个别钥匙串条目第一次被新程序访问时，宿主机屏幕上会弹出确认框，需要在宿主机上点一次「始终允许」。
- `hostrun --ls` 的第一行会显示当前状态。关闭：`setup-vm.sh --keychain off`。

## hostrun 用法

`setup-vm.sh` 会把 `hostrun` 装到虚拟机的 `~/.local/bin/`。它把当前目录自动换算成宿主机路径，然后在宿主机上执行：

```bash
cd "/Volumes/My Shared Files/Home/code/某项目"
hostrun npm run build              # 前台执行，输出和退出码原样返回
hostrun 'npm ci && npm test'       # 一整串 shell 命令用引号括起来
hostrun -d build npm run build     # 后台执行，立刻返回，任务名 build
hostrun --wait build -T 300        # 等它跑完，最多等 300 秒（超时返回 124，任务继续跑）
hostrun --log build                # 看日志（-f 持续跟踪）
hostrun --ls                       # 列出宿主机上运行中和最近结束的任务
hostrun --attach 任务名            # 接回一个任务：从头输出并跟到结束，返回它的退出码
hostrun --kill build               # 结束任务
hostrun --clean                    # 删除已结束任务的日志
hostrun --path ~/Desktop/code      # 把虚拟机路径换算成宿主机路径
hostrun --fixperms 某目录          # 让共享目录里的文件对组可写，修复宿主机上的 Permission denied
hostrun -t htop                    # 交互式命令：分配终端直接执行
hostrun -H 'brew install jq'       # 和目录无关的命令：在宿主机的主目录里执行（当前目录不在共享目录里也能用）
hostrun --shim ffmpeg              # 给宿主机上的 ffmpeg 建一个转发命令，之后在虚拟机里直接敲 ffmpeg
hostrun --shims                    # 列出转发命令；--unshim 名字 删除
hostrun --link-skill 名字          # 把宿主机 skill 库（~/.agents/skills）里的 skill 链接进虚拟机
hostrun --sync                     # 照宿主机上的清单接上全部 skill 和转发命令
hostrun --heal                     # 共享目录里的东西或 skill 突然看不到了：核对并自动修复
hostrun --refresh 路径             # 同上，只刷新指定的路径
```

- **前台命令被中断或超时后，任务不会停。** 用 `hostrun --ls` 找到它（名字是 `fg-` 开头），再 `--attach` 接回，或 `--kill` 结束。在终端里按 Ctrl-C 则会同时结束宿主机上的任务。
- 标准输入会转发给前台命令，所以 `hostrun 'bash -s' < 脚本.sh` 可以运行宿主机看不到的脚本。在 `while read` 循环里调用时加 `-n`。
- 当前目录如果不在共享目录里，宿主机是看不到的，`hostrun` 会直接报错，不会在错误的目录里执行。和目录无关的命令加 `-H`，在宿主机的主目录里执行。
- 任务的记录在宿主机的 `~/.cache/vmjobs/`：前台任务结束 10 分钟后自动清理，后台任务的日志保留 7 天。

## 大脑和身体：工具和 skill 装在哪里

原则：**虚拟机里只留 Claude 自己（大脑），工具和 skill 都装在宿主机上（身体）。** 这样换一台虚拟机、换一个 Claude，甚至同时开几台虚拟机各跑一个 Claude，接上的都是同一副身体。新虚拟机怎么接上，见 [NEW-VM.md](NEW-VM.md)。

为什么 skill 也放宿主机，而不是「skill 是 Claude 的能力，所以放虚拟机」：Claude 用 skill 只要求读得到，不要求文件存在哪。划分的标准应该是「丢了可惜」还是「随时可以重来」。虚拟机是随时可以回滚、重建的那一边，自己写的 skill 是资产，不该只存在那里。放宿主机还有两个好处：多台虚拟机共用一份，不会各自漂移；skill 自带的重型脚本，宿主机可以原地运行。

**数据放在宿主机的这些位置：**

| 数据 | 位置 | 说明 |
|---|---|---|
| skill | `~/.agents/skills/` | 宿主机上各种 AI 工具共用的 skill 库，Claude、Codex 等都从这里链接。虚拟机的 `~/.claude/skills/` 里只有指向它的符号链接 |
| 清单 | `~/.config/claude-vm-hostrun/manifest` | 记录链接了哪些 skill、建了哪些转发命令。新虚拟机照着它一次接上 |
| 命令行工具 | brew、npm 等的默认位置 | 不搬动 |
| 项目 | `~/code` 等 | 本来就在宿主机 |
| 任务日志 | `~/.cache/vmjobs` | 可以随时丢 |

**命令行工具**
1. 装在宿主机：`hostrun -H 'brew install xxx'`（`npm i -g`、`pip install` 等同理）。`-H` 表示在宿主机的主目录里执行。
2. 在虚拟机里建一个转发命令：`hostrun --shim xxx`。它是 `~/.local/bin/xxx` 里的一个小脚本，把调用原样转到宿主机上执行，输出和退出码原样返回。
3. 之后虚拟机里的脚本和 skill 直接调用 `xxx` 就行。

转发命令会做两件事：当前目录在共享目录里时，在宿主机对应的目录里执行，否则在宿主机主目录里执行；参数里指向共享目录的绝对路径会自动换成宿主机路径。指向虚拟机本地文件的参数宿主机看不到，会给出提醒。

**skill**
1. 在宿主机上安装，让文件落在 `~/.agents/skills/<名字>/`。
2. `hostrun --link-skill <名字>` 在虚拟机的 `~/.claude/skills/` 里建一个符号链接，并记进清单。
3. skill 自带的脚本就在共享目录里，用 `hostrun` 在宿主机上原地运行。

虚拟机里已经有的 skill，用 `scripts/migrate-skills.sh` 搬到宿主机：默认只预览，加 `--apply` 执行。执行前会备份宿主机的 skill 库，虚拟机里原来的目录移到废纸篓。

**清单和同步**

`--shim` 和 `--link-skill` 会自动记进清单。`hostrun --sync` 照清单把当前这台虚拟机接上，可以重复运行；`setup-vm.sh` 最后会自动执行一次。

**留在虚拟机里的**
- 按本机情况生成的 `claude-vm-hostrun` skill、应用自己管理的 skill（桌面版同步的、插件带的）。
- 必须和 Claude 在同一台机器上的东西：Claude 应用的插件、按默认方式启动的 MCP 服务。
- 还在试用、不确定留不留的 skill 可以先装在虚拟机里，确定要留再搬到宿主机。

**代价**
- skill 依赖共享目录：共享没挂上时这些 skill 暂时不可用（这时 `hostrun` 也用不了）。
- 虚拟机快照管不到 skill：回滚快照时 skill 不会跟着回退。宿主机的 skill 库自己做好备份。
- 改一个 skill，所有虚拟机和宿主机上的 AI 工具都会受影响。

全局规则里已经写明这条原则：用户给的安装指令，哪怕是可以直接运行的命令，Claude 也会改到宿主机上执行。

## 共享目录的文件权限

**现象：** 虚拟机在共享目录里新建的文件和文件夹，到了宿主机上归 **root** 所有，这是 Parallels 的行为，目前没有找到对应的设置。如果不处理，会出现两个问题：
- 宿主机用户改不了这些文件，在这些文件夹里也建不了新文件。比如在虚拟机建的项目里，宿主机跑 `npm install` 会报 `Permission denied`。
- 虚拟机建的 git 仓库，宿主机上的 git 会以 `dubious ownership` 为由拒绝操作。

**处理方法：**
1. **让虚拟机新建的文件对组可写（umask 002）。** 宿主机用户在 staff 组里，所以文件虽然归 root，宿主机照样能读写、新建和删除。
   - 终端和 shell 命令：`setup-vm.sh` 会在虚拟机的 `~/.zshenv` 里设置。
   - 图形界面 App（包括 Claude 桌面版的文件读写工具）：需要你手动运行一次 `sudo launchctl config user umask 002`，然后重启虚拟机。
2. **新建项目、`git init`、`git clone` 都在宿主机上做**（用 `hostrun`）。这样仓库目录和 `.git` 归宿主机用户所有，git 不会再报错。全局规则里已经写明，Claude 会照做。
3. **修复以前建的文件：** 运行 `hostrun --fixperms <路径>`。如果是虚拟机建的 git 仓库，就在宿主机上复制一份再替换原目录，不需要放宽 git 的 `safe.directory`。

## 常见问题

**宿主机的 IP 会变吗？**
在 Parallels 的「共享网络」模式下，宿主机在虚拟网络里的地址（默认 `10.211.55.2`）是 Parallels 网络配置里写死的，不是 DHCP 分配的。可以在宿主机上运行 `prlsrvctl net info Shared` 确认。
- 不会变：重启宿主机或虚拟机、休眠唤醒、换 Wi-Fi、宿主机在局域网里的 IP 变了、平常升级 Parallels。
- 会变：在 Parallels 里改了共享网络的网段或点了「恢复默认」、把虚拟机网络改成「桥接」或「仅主机」、卸载重装 Parallels。
- 变了的话，重新运行一次 `setup-vm.sh`，它会重新探测。

虚拟机自己的地址是 DHCP 分配的，理论上可能变，但整套方案只连宿主机，不依赖虚拟机的地址。

**支持 Parallels 以外的虚拟机软件吗？**
只在 Parallels 上实测过。脚本对其他软件做了这些适配，但没有验证：
- 宿主机地址：先试默认网关所在网段的 `.2`（Parallels），再试网关本身（UTM、Tart 等基于 Apple 虚拟化框架的 NAT，宿主机就是网关）。都不对就用 `--host-ip` 指定。
- 共享目录：挂载位置不是 `/Volumes/My Shared Files/Home` 时，用 `--share 路径` 或 `--map 虚拟机路径=宿主机路径` 指定。
- 宿主机和虚拟机都需要是 macOS（脚本用到了 zsh、`launchctl`、macOS 版的 `stat`）。

**只想共享部分目录，不共享整个主目录？**
可以。在虚拟机软件里只共享需要的目录（比如 `code` 和桌面），然后告诉脚本对应关系：

```bash
bash setup-vm.sh --share '' --host-user 宿主机用户名 \
  --map "/Volumes/My Shared Files/code=/Users/宿主机用户名/code" \
  --map "/Volumes/My Shared Files/Desktop=/Users/宿主机用户名/Desktop"
```

这样虚拟机读不到宿主机的 `~/.ssh`、`~/.aws` 等目录。代价是：公钥只能在宿主机终端里安装；宿主机用户名要手动指定。注意改共享设置会改变项目在虚拟机里的路径。

**宿主机上能用的命令，hostrun 里说找不到？**
通过 SSH 执行的命令用的是配置时存下来的 PATH 和环境变量快照。之后在宿主机上装了新工具、改了 `~/.zshrc`，要重新运行一次 `setup-vm.sh` 刷新。临时想用完整的终端环境，可以 `hostrun 'zsh -lic "命令"'`。

**虚拟机该分多少内存和 CPU？**
重活都交给宿主机后，虚拟机只需要满足 Claude 本身的开销。实测只开一两个会话时，Claude 应用约 1.5–2 GB，整个虚拟机实际占用约 5 GB。
- 需要注意：分给 macOS 虚拟机的内存，它会拿来做文件缓存，基本不会还给宿主机。分得越多，宿主机跑重活时能用的就越少。
- 建议：一般用法给 6 GB、4 核；会同时开几个会话、用内置浏览器、跑子代理，给 8 GB、6 核；宿主机内存宽裕的话，多留一些余量也没问题。
- 修改需要先把虚拟机**关机**（不是重启），再到虚拟机软件的硬件配置里调整。

**虚拟机里最少需要留什么？**
实测清理到这个程度后一切正常：Claude 应用、命令行开发工具（git 依赖它）、node、一个 Python、poppler（读 PDF，宿主机上没有时才留），外加 `hostrun` 和转发命令。语音识别、深度学习框架、ffmpeg 这类宿主机上有的工具，卸掉后用 `hostrun --shim` 转发，虚拟机里的脚本不用改。

**虚拟机里原来装的开发环境要不要删？**
判断标准：Claude 自己运行要用的、轻量的留下；吃算力的、宿主机已经有的可以删。
- 建议保留：Claude 应用及其配置、命令行开发工具（git 依赖它）、node（插件、MCP 服务、各类命令行工具要用）、一个 Python（技能里的小脚本要用）、读 PDF 之类的轻量工具（宿主机上没有的尤其要留）。
- 可以删：语音识别、深度学习框架、视频编解码这类重型组件（宿主机已有的前提下），以及 Homebrew、pip 的下载缓存和模型缓存。
- 删除时只卸载顶层的包，再运行 `brew autoremove` 让 Homebrew 自己判断哪些依赖没人用，不要手动按清单删依赖，否则可能误删还在用的库。删之前先拍一个快照。
- 依赖被删掉的本地脚本，改用 `hostrun` 在宿主机上运行。脚本放在虚拟机自己的目录里、宿主机看不到时，可以用 `hostrun 'bash -s' < 脚本` 把内容传过去。

**为什么有些命令通过 hostrun 跑会失败，在宿主机终端里跑却正常？**
SSH 会话读不到宿主机的钥匙串，也弹不出图形界面的授权窗口。凡是登录凭据存在钥匙串里的工具（比如 `gh`、部分 git 凭据、各类桌面应用的命令行），通过 SSH 运行时都会表现为「未登录」。这类操作请在宿主机终端里自己运行；`sudo` 需要密码，也一样。

git 推送是例外：只要宿主机上有一把已经登记到 GitHub 的 SSH 密钥，并且没有设置密码短语（用 `hostrun 'ssh -T git@github.com'` 测试），把仓库的远程地址改成 SSH 形式（`git@github.com:用户/仓库.git`），就能通过 `hostrun git push` 推送，不需要钥匙串。

**skill 或共享目录里的文件突然看不到了？**
运行 `hostrun --heal`。这是虚拟机共享目录驱动的缓存问题，文件没有丢。实测会在两种情况之后出现：给运行中的虚拟机拍快照，以及虚拟机挂起后再恢复（关掉 Parallels 窗口或退出 Parallels 时，默认就是挂起）。

想让它自动修复，可以打开定时任务：`setup-vm.sh --watchdog on` 会在虚拟机里装一个每两分钟运行一次 `hostrun --heal -q` 的后台任务。默认不装。经常挂起虚拟机的话，建议打开。

**多台虚拟机可以共用一台宿主机吗？**
可以。每台虚拟机有自己的一把密钥（公钥注释是 `claude-vm-hostrun:<虚拟机名>`，方便单独撤销）。`hostrun --ls` 会显示每个任务来自哪台虚拟机。后台任务名是所有虚拟机共用的，起名时避免重复。

## 踩过的坑

搭建和使用过程中实际遇到的问题，记下来避免再犯。

| 坑 | 现象 | 正确做法 |
|---|---|---|
| **Claude 把宿主机上能做的事推给用户** | `gh` 通过 SSH 读不到钥匙串里的登录状态，Claude 就让用户去宿主机终端里运行 `git push`，违背了这套方案的初衷 | 先找不依赖钥匙串的替代路径。git 推送走宿主机的 GitHub SSH 密钥，`hostrun git push` 就能推。全局规则里已经写明：能通过 SSH 做的事，Claude 一律自己做 |
| 虚拟机新建的文件在宿主机上归 root | 宿主机上 `gh repo create` 写不进 `.git/config`，git 报 `dubious ownership` | 虚拟机设置 `umask 002`，包括 `launchctl config user umask 002`；新建项目、`git init`、`git clone` 放到宿主机上做 |
| Claude 桌面版的文件工具不读 `~/.zshenv` | 文件工具新建的文件仍然是 `-rw-r--r--`，宿主机写不了 | 用 `launchctl` 给图形界面 App 设置 umask，并重启虚拟机 |
| SSH 会话读不到钥匙串 | `gh`、https 方式的 git 推送在 `hostrun` 里显示「未登录」 | git 改用 SSH 地址；真正只能靠钥匙串的操作（建仓库、改可见性），才请用户在宿主机上做 |
| 在 Claude 输入框里用 `!` 运行命令 | 命令在虚拟机里执行，`~` 是虚拟机自己的主目录，找不到宿主机上的项目 | 宿主机上的事交给 Claude 用 `hostrun` 做 |
| 前台命令被中断后变成孤儿进程 | 早期版本直接用 ssh 执行：`hostrun npm run build` 超时后，本地的 ssh 退出了，宿主机上的进程还在跑，看不到也接不回 | 所有任务都放进宿主机的 tmux，前台只是跟着看输出；中断后用 `--ls`、`--attach`、`--kill` 管理 |
| SSH 下的环境变量不全 | 只有 PATH 和终端里一致，Homebrew 镜像、conda、LANG 等变量没带上，`brew install` 走了默认源 | 配置时把终端里导出的环境变量也存进快照 |
| 设置了 UTF-8 的 LANG 之后脚本出错 | `"$CPU，$NCPU 核"` 报 `unbound variable`：UTF-8 环境下，bash 3.2 把变量名后面紧跟的中文标点当成了变量名的一部分。修过一次后，新写的代码里又犯了一次 | 变量后面紧跟非 ASCII 字符时一律写成 `${变量}`；`tests/test-local.sh` 会扫描所有脚本，发现这种写法就失败 |
| 快照把自己读了回来 | 第二次运行时，旧快照里的变量被当成「终端里的环境」再存一遍，删掉的变量永远删不掉 | 读取终端环境时用 `env -i` 启动干净的 shell，并让旧快照段不生效 |
| 配置文件里的标记不成对 | 只剩开始标记、没有结束标记时，重跑脚本会把标记后面的内容全部删掉 | 脚本改写前先检查标记是否成对，不成对就停下来，不改文件 |
| 后台任务和用户自己的 tmux 混在一起 | `hostrun --kill dev` 可能结束用户自己叫 `dev` 的 tmux 会话 | 任务改用独立的 tmux 服务（`tmux -L vmjobs`），并且不读用户的 tmux 配置 |
| 参数以 `=` 开头 | `hostrun test a == b` 报 `= not found`：zsh 把 `==` 当成命令路径去展开 | 参数统一用单引号转义，不用 `printf %q` |
| 用符号链接进入共享目录 | 在 `~/code`（指向共享目录的符号链接）下运行 hostrun，报「宿主机看不到」 | 换算路径前先解析符号链接 |
| bash 的 trap 要等子进程结束才执行 | 本地收到终止信号后，「任务还在运行」的提示要等 ssh 跑完才打印，已经晚了 | ssh 放到后台再 `wait`，信号一到 trap 立刻执行 |
| 以为宿主机上的工具装了就能用 | 宿主机上有飞书 `lark-cli`，但通过 SSH 调用报 `keychain access blocked`：它的密钥在钥匙串里。如果直接卸载虚拟机里的那一份，飞书相关的 skill 会全部失效 | 打开钥匙串模式，让任务跑在宿主机的桌面登录会话里。卸载虚拟机里的工具之前，先用 `hostrun 工具 状态命令` 确认宿主机上的那份能用 |
| 用密码解锁钥匙串 | 想把宿主机登录密码存起来，每次用 `security unlock-keychain` 解锁 | 不这样做：密码会以明文形式留在文件里。改用钥匙串模式，钥匙串本来就在桌面登录时解锁了，让任务跑进那个会话即可 |
| 可选功能的默认值写成「关闭」 | 不带参数重跑配置脚本时，把手动装好的 LaunchAgent 卸载了 | 没指定时沿用上次的设置；从没设置过就不去动它。只有明确传 `on`、`off` 才改 |
| 共享目录的缓存过期 | 给运行中的虚拟机拍快照之后（4 次里 4 次都出现），以及虚拟机挂起后再恢复之后（实测 1 次：恢复后宿主机的桌面目录和 69 个 skill 在虚拟机里都看不到，一个多小时没有自己恢复），宿主机上明明有的目录，虚拟机里 `ls` 却报 `No such file or directory`：skill 库看不到，链接进来的 skill 全部读不到，有一次连当前的项目目录都「消失」了。有时几秒后自己恢复，有时会一直卡住。原因是虚拟机的共享目录驱动缓存了过期的结果，文件并没有丢。重启虚拟机没有出现过。判断是不是挂起恢复过：宿主机上运行虚拟机的进程（`com.apple.Virtualization.VirtualMachine`）的启动时间比虚拟机里 `uptime` 算出的开机时间晚 | 运行 `hostrun --heal`：它向宿主机核对几个关键目录，发现虚拟机里看不到的，就在宿主机上那个目录里新建再删除一个临时目录，让缓存失效（只建临时文件不够）。实测卡住 30 多秒的情况一运行就恢复。只刷新一个路径的 `hostrun --refresh` 有一次没刷新成功，`--heal` 成功了，优先用 `--heal`。经常挂起虚拟机的话，打开 `setup-vm.sh --watchdog on` 让它自动修复 |
| 卸载一个包，`python3` 换了版本 | 卸载 whisper 时，它带来的 python 3.15 一起被卸掉，`python3` 悄悄变成了系统自带的 3.9.6 | 卸载后检查 `python3 --version`。Homebrew 的带版本号的 python 只提供 `python3.13` 这样的命令，不带版本号的在它的 `libexec/bin` 里，需要自己链接到 PATH 上 |
| 命令串起来时前一步失败了没发现 | 「先保护要留的库，再卸载」写成一行，保护那步因为参数没有拆开而失败，卸载照样执行了。这次碰巧没有删到要留的库 | 有先后依赖的破坏性操作用 `&&` 连接，前一步失败就停下 |
| skill 两边各放一份 | 宿主机和虚拟机各有几十个同名 skill，版本差了两个月；宿主机上还有 26 个 skill 链接本来就是坏的，一直没人发现 | 只留一份，放在宿主机的 skill 库，其他地方都用链接。搬之前用 `migrate-skills.sh` 预览 |
| 两边同时操作同一个 git 仓库 | 在虚拟机里 `git commit` 报 `Could not read <对象>`。原因：宿主机上的 `git fetch`、`git push` 会在后台自动整理对象（打包、删除零散对象），虚拟机里的 git 正好在这时去读。仓库没有坏，提交其实已经成功 | 先在宿主机上确认：`hostrun 'git fsck && git log --oneline -3'`，然后重试。给共享目录里的仓库设置 `git config gc.autoDetach false`，让整理在宿主机的命令返回前做完，不留到后台 |
| 管理子命令和真实命令重名 | 早期的 `hostrun ls -la` 被当成「列出后台任务」 | 管理功能统一改成 `--ls`、`--log` 这类以 `--` 开头的参数 |
| 通过 stdin 把脚本传给 `bash -s` | 脚本里的子进程读 stdin 时，会把后面的脚本吞掉 | 脚本用 base64 编码后，通过命令行参数传过去 |
| Homebrew 的依赖关系记录不全 | `brew deps` 没列出 node 实际链接的库，手动按清单删会把 node 弄坏 | 只卸载顶层的包，再运行 `brew autoremove` |

## 文件

| 文件 | 作用 |
|---|---|
| `NEW-VM.md` | 换大脑 SOP：把一台新虚拟机接上原来的身体，多台虚拟机同时用的注意事项 |
| `REPLICATE.md` | 第一次搭建这套方案时的详细步骤（写给虚拟机里的 Claude） |
| `scripts/setup-vm.sh` | 虚拟机端一键配置，可以重复运行 |
| `scripts/setup-host.sh` | 宿主机端配置（装 tmux、存 PATH 和环境变量快照），由 `setup-vm.sh` 通过 SSH 自动执行 |
| `scripts/hostrun` | 任务下发工具。宿主机上运行的那部分逻辑也在这个文件里，每次随命令一起发过去，宿主机上不用安装 |
| `scripts/migrate-skills.sh` | 把虚拟机里的 skill 搬到宿主机的 skill 库，换成链接。默认只预览 |
| `scripts/verify.sh` | 端到端自检（需要连宿主机） |
| `tests/test-local.sh` | 本地测试：语法、路径换算、参数转义、配置段改写、shellcheck（不需要连宿主机） |
| `templates/CLAUDE.md.tmpl` | 写入虚拟机 `~/.claude/CLAUDE.md` 的核心规则模板 |
| `templates/SKILL.md.tmpl` | 安装到虚拟机 `~/.claude/skills/claude-vm-hostrun/` 的 skill 模板：详细用法和排错，按需加载 |

## 开发

- 脚本要兼容 macOS 自带的 `/bin/bash` 3.2。
- 改完后先跑本地测试，再跑端到端自检：

```bash
hostrun bash tests/test-local.sh
```

```bash
bash scripts/verify.sh
```

本地测试里的 shellcheck 需要宿主机上装了它（`brew install shellcheck`），没装会跳过。

## 卸载

在虚拟机里：
- 删除 `~/.ssh/config` 中 `claude-vm-hostrun` 标记之间的内容。
- 删除 `~/.claude/CLAUDE.md` 中 `claude-vm-hostrun` 标记之间的内容，以及 `~/.claude/skills/claude-vm-hostrun/` 目录。
- 删除 `~/.local/bin/hostrun`、`~/.config/claude-vm-hostrun/`、`~/.ssh/id_<别名>*`，以及 `hostrun --shims` 列出的转发命令（先用 `hostrun --unshim`）。
- `~/.claude/skills/` 里指向宿主机的 skill 链接：不再共享目录的话会失效，按需删除。
- 删除 `~/.zshenv` 中 `claude-vm-hostrun` 标记之间的内容。如果不再需要，运行 `sudo launchctl config user umask 022` 恢复默认值。

在宿主机上：
- 删除 `~/.zshenv` 中 `claude-vm-hostrun` 标记之间的内容。
- 删除 `~/.ssh/authorized_keys` 里注释为 `claude-vm-hostrun:<虚拟机名>` 的那一行。
- 不需要的话执行 `brew uninstall tmux`，并删除 `~/.cache/vmjobs`、`~/.config/claude-vm-hostrun/`。打开过钥匙串模式的话先运行 `setup-vm.sh --keychain off`。
- `~/.agents/skills/` 是宿主机自己的 skill 库，不属于本方案，不要删。

## 许可证

[MIT](LICENSE)
