# claude-vm-hostrun

让 Claude 在 Parallels 虚拟机里运行，环境干净、可以随时回滚；耗时、吃 CPU、占内存的任务通过 SSH 交给物理宿主机执行，没有虚拟化带来的性能损耗。

```
┌──────────── 虚拟机（macOS，Parallels）────────────┐        ┌──────────── 物理宿主机（macOS）────────────┐
│ Claude Code / 插件 / MCP / 各种实验               │  SSH   │ 真正跑任务：构建、测试、渲染、推理、爬虫…  │
│ 读代码、改代码、git                              │ ─────▶ │ tmux 托管长任务，日志写到 ~/.cache/vmjobs   │
│ hostrun：自动把当前目录换算成宿主机路径再下发      │        │                                            │
│                                                  │        │                                            │
│ /Volumes/My Shared Files/Home/…  ◀── 同一份文件 ──▶  ~/…（宿主机主目录）                            │
└──────────────────────────────────────────────────┘        └────────────────────────────────────────────┘
```

## 为什么这样做

| 目标 | 怎么实现 |
|---|---|
| Claude 运行环境干净 | Claude、它装的工具、插件、配置和试验都留在虚拟机里。可以用 Parallels 快照随时回滚，不会弄乱物理机。 |
| 不损失性能 | 重活通过 `ssh host` 在物理机上原生执行（本机实测：M5 Pro，18 核，48 GB）。 |
| 文件不用来回拷 | 宿主机主目录共享进虚拟机，两边是同一份文件。宿主机上生成的产物，虚拟机里立刻能看到。 |
| 断线不丢任务 | 长任务放进宿主机的 tmux，SSH 断开后任务照样跑完，日志可以随时查看。 |

## 边界（请先读）

这套方案隔离的是 **Claude 自己的运行环境**，并不是一个安全沙箱：

- 通过 `ssh host` 下发的命令，以宿主机登录用户的权限执行，能做的事情和你在宿主机上打开终端一样多。
- 共享进来的宿主机主目录在虚拟机里是可读写的。
- 所以，虚拟机里 Claude 的权限设置（auto 模式、允许清单）同样决定了它能对宿主机做什么。

宿主机只会多出这些东西：tmux（Homebrew 安装）、`~/.zshenv` 里一段带标记的 PATH 配置、`~/.ssh/authorized_keys` 里每台虚拟机各一行公钥，以及 `~/.cache/vmjobs/` 日志目录。

## 快速开始（新虚拟机）

前提：
1. 用 Parallels，网络选「共享网络」（默认设置），并在共享里开启宿主机主目录（默认就是 `Home`）。
2. 宿主机：「系统设置 → 通用 → 共享 → 远程登录」打开；点 ⓘ，勾选「允许远程用户完全磁盘访问」。

在虚拟机终端里运行（第一次运行会生成密钥，并告诉你怎么装公钥）：

```bash
bash "/Volumes/My Shared Files/Home/code/claude-vm-hostrun/scripts/setup-vm.sh"
```

照提示把公钥装到宿主机后，**再运行一次同一条命令**。第二次会完成剩下的所有步骤并自检。

如果是让虚拟机里的 Claude 来配置，直接告诉它：

> 按 `/Volumes/My Shared Files/Home/code/claude-vm-hostrun/REPLICATE.md` 把这台虚拟机配好。

## hostrun 用法

`setup-vm.sh` 会把 `hostrun` 装到虚拟机的 `~/.local/bin/`。它会把当前目录自动换算成宿主机路径，然后在宿主机上执行：

```bash
cd "/Volumes/My Shared Files/Home/code/某项目"
hostrun npm run build              # 前台执行，输出和退出码原样返回
hostrun 'npm ci && npm test'        # 一整串 shell 命令用引号括起来
hostrun -d build npm run build      # 后台放进宿主机 tmux，会话名 build
hostrun --log build                   # 看日志（-f 持续跟踪）
hostrun --wait build                  # 等它跑完，打印结尾日志和退出码
hostrun --ls                          # 列出宿主机上的后台任务
hostrun --kill build                  # 结束任务
hostrun --path ~/Desktop/code         # 把虚拟机路径换算成宿主机路径（支持 Finder 替身）
hostrun -C /Users/<宿主机用户>/code/x make   # 指定工作目录（共享路径或宿主机路径都可以）
```

当前目录如果不在共享目录里，宿主机是看不到的，`hostrun` 会直接报错，不会在错误的目录里执行。

## 文件

| 文件 | 作用 |
|---|---|
| `REPLICATE.md` | 写给虚拟机里的 Claude 的复刻步骤，读完就能照做 |
| `scripts/setup-vm.sh` | 虚拟机端一键配置，可以重复运行 |
| `scripts/setup-host.sh` | 宿主机端配置（装 tmux、补 PATH），由 `setup-vm.sh` 通过 SSH 自动执行 |
| `scripts/hostrun` | 任务下发工具 |
| `scripts/verify.sh` | 端到端自检 |
| `templates/CLAUDE.md.tmpl` | 写入虚拟机 `~/.claude/CLAUDE.md` 的全局规则模板 |

## 卸载

在虚拟机里：
- 删除 `~/.ssh/config` 中 `claude-vm-hostrun` 标记之间的内容。
- 删除 `~/.claude/CLAUDE.md` 中 `claude-vm-hostrun` 标记之间的内容。
- 删除 `~/.local/bin/hostrun`、`~/.config/claude-vm-hostrun/`、`~/.ssh/id_<别名>*`。

在宿主机上：
- 删除 `~/.zshenv` 中 `claude-vm-hostrun` 标记之间的内容。
- 删除 `~/.ssh/authorized_keys` 里注释为 `claude-vm-hostrun:<虚拟机名>` 的那一行。
- 不需要的话执行 `brew uninstall tmux`，并删除 `~/.cache/vmjobs`。
