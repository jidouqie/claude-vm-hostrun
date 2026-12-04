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

## 解决的痛点

用 AI 编程助手久了，很容易卡在一个两难里：

1. **直接在真机上跑 Claude，环境会越来越乱。** Claude 会装各种全局工具、插件和 MCP 服务，改 shell 配置，试各种依赖版本。时间一长，真机上堆满来源不明的东西，出了问题也说不清是谁改的，更没法一键还原。
2. **把 Claude 关进虚拟机，环境干净了，性能却打了折扣。** 编译、跑测试、视频渲染、模型推理这些重活在虚拟机里明显更慢，内存也要和宿主机分着用。机器越好，浪费越明显。
3. **现有的隔离方案大多是二选一。** 要么让 Claude 和计算都在真机上跑（快但乱），要么都在虚拟机或容器里跑（干净但慢）。很少有方案把两者拆开。
4. **自己手动拆开也很麻烦。** 用 SSH 把命令发到宿主机，每次都要换算路径；非交互的 SSH 会话找不到 brew、node；任务一断线就停；每台新虚拟机都要从头配一遍。

## 方案

把「Claude 在哪里运行」和「计算在哪里执行」拆开：

- **Claude 运行在虚拟机里。** Claude 本身、它的插件、MCP、配置和各种试验都只留在虚拟机里。弄乱了，回滚 Parallels 快照就行，物理机不受影响。
- **重活交给物理机执行。** 编译、测试、渲染、推理、装依赖这些耗时或吃资源的任务，通过 SSH 在物理机上原生执行，没有虚拟化损耗。
- **两边看到同一份文件。** 宿主机的主目录共享进虚拟机。虚拟机里改的代码，物理机上直接能编译；物理机生成的产物，虚拟机里立刻能看到，不需要拷贝。
- **`hostrun` 把下发变成一条命令。** 它自动把虚拟机路径换算成宿主机路径（Finder 替身也能识别），并原样返回输出和退出码。长任务用 `-d` 放进宿主机的 tmux，SSH 断开也不会停。
- **全局规则让 Claude 自己判断。** 配置脚本会往虚拟机的 `~/.claude/CLAUDE.md` 写一段规则：哪些操作该交给宿主机、怎么换算路径、怎么下发。之后这台虚拟机上的每个 Claude 会话都会自动遵守，不用每次提醒。
- **新虚拟机可以一键复刻。** 运行一次 `setup-vm.sh` 就能配好，也可以把 `REPLICATE.md` 交给虚拟机里的 Claude，让它照着配。整个过程只有「把公钥装到宿主机」这一步需要人手动操作。

| 目标 | 怎么实现 |
|---|---|
| Claude 运行环境干净 | Claude、它装的工具、插件、配置和试验都只留在虚拟机里，可以用快照随时回滚 |
| 不损失性能 | 重活通过 SSH 在物理机上原生执行 |
| 文件不用来回拷 | 共享主目录，两边是同一份文件 |
| 断线不丢任务 | 长任务放进宿主机的 tmux，日志随时可查，结束时记录退出码 |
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

最后，在虚拟机终端里运行下面这条命令（需要输入虚拟机的登录密码），然后重启虚拟机。原因见下面的「共享目录的文件权限」：

```bash
sudo launchctl config user umask 002
```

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
hostrun --fixperms 某目录             # 让共享目录里的文件对组可写，修复宿主机上的 Permission denied
```

当前目录如果不在共享目录里，宿主机是看不到的，`hostrun` 会直接报错，不会在错误的目录里执行。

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
- 变了的话，重新运行一次 `setup-vm.sh`，它会根据虚拟机的默认网关重新探测。

虚拟机自己的地址是 DHCP 分配的，理论上可能变，但整套方案只连宿主机，不依赖虚拟机的地址。

**虚拟机该分多少内存和 CPU？**
重活都交给宿主机后，虚拟机只需要满足 Claude 本身的开销。实测只开一两个会话时，Claude 应用约 1.5–2 GB，整个虚拟机实际占用约 5 GB。
- 需要注意：分给 macOS 虚拟机的内存，它会拿来做文件缓存，基本不会还给宿主机。分得越多，宿主机跑重活时能用的就越少。
- 建议：一般用法给 6 GB、4 核；会同时开几个会话、用内置浏览器、跑子代理，给 8 GB、6 核；宿主机内存宽裕的话，多留一些余量也没问题。
- 修改需要先把虚拟机**关机**（不是重启），再到 Parallels 的「配置 → 硬件 → CPU 与内存」里调整。

**虚拟机里原来装的开发环境要不要删？**
判断标准：Claude 自己运行要用的、轻量的留下；吃算力的、宿主机已经有的可以删。
- 建议保留：Claude 应用及其配置、命令行开发工具（git 依赖它）、node（插件、MCP 服务、各类命令行工具要用）、一个 Python（技能里的小脚本要用）、读 PDF 之类的轻量工具（宿主机上没有的尤其要留）。
- 可以删：语音识别、深度学习框架、视频编解码这类重型组件（宿主机已有的前提下），以及 Homebrew、pip 的下载缓存和模型缓存。
- 删除时只卸载顶层的包，再运行 `brew autoremove` 让 Homebrew 自己判断哪些依赖没人用，不要手动按清单删依赖，否则可能误删还在用的库。删之前先拍一个快照。
- 依赖被删掉的本地脚本，改用 `hostrun` 在宿主机上运行。脚本放在虚拟机自己的目录里、宿主机看不到时，可以用 `hostrun 'bash -s' < 脚本` 把内容传过去。

**为什么有些命令通过 hostrun 跑会失败，在宿主机终端里跑却正常？**
SSH 会话读不到宿主机的钥匙串，也弹不出图形界面的授权窗口。凡是登录凭据存在钥匙串里的工具（比如 `gh`、部分 git 凭据、各类桌面应用的命令行），通过 SSH 运行时都会表现为「未登录」。这类操作请在宿主机终端里自己运行；`sudo` 需要密码，也一样。

git 推送是例外：只要宿主机上有一把已经登记到 GitHub 的 SSH 密钥，并且没有设置密码短语（用 `hostrun 'ssh -T git@github.com'` 测试），把仓库的远程地址改成 SSH 形式（`git@github.com:用户/仓库.git`），就能通过 `hostrun git push` 推送，不需要钥匙串。

**共享目录里的文件在宿主机上为什么归 root？**
见上面的「共享目录的文件权限」。

## 踩过的坑

搭建和使用过程中实际遇到的问题，记下来避免再犯。

| 坑 | 现象 | 正确做法 |
|---|---|---|
| **Claude 把宿主机上能做的事推给用户** | `gh` 通过 SSH 读不到钥匙串里的登录状态，Claude 就让用户去宿主机终端里运行 `git push`，违背了这套方案的初衷 | 先找不依赖钥匙串的替代路径。git 推送走宿主机的 GitHub SSH 密钥，`hostrun git push` 就能推。全局规则里已经写明：能通过 SSH 做的事，Claude 一律自己做 |
| 虚拟机新建的文件在宿主机上归 root | 宿主机上 `gh repo create` 写不进 `.git/config`，git 报 `dubious ownership` | 虚拟机设置 `umask 002`，包括 `launchctl config user umask 002`；新建项目、`git init`、`git clone` 放到宿主机上做 |
| Claude 桌面版的文件工具不读 `~/.zshenv` | 文件工具新建的文件仍然是 `-rw-r--r--`，宿主机写不了 | 用 `launchctl` 给图形界面 App 设置 umask，并重启虚拟机 |
| SSH 会话读不到钥匙串 | `gh`、https 方式的 git 推送在 `hostrun` 里显示「未登录」 | git 改用 SSH 地址；真正只能靠钥匙串的操作（建仓库、改可见性），才请用户在宿主机上做 |
| 在 Claude 输入框里用 `!` 运行命令 | 命令在虚拟机里执行，`~` 是虚拟机自己的主目录，找不到宿主机上的项目 | 宿主机上的事交给 Claude 用 `hostrun` 做 |
| 前台命令被中断后变成孤儿进程 | `hostrun npm run build` 超时或被中断，本地的 ssh 退出了，宿主机上的进程还在跑，`--ls` 里也看不到 | 预计超过一分钟的命令一律用 `hostrun -d`；孤儿进程用 `ssh host 'pgrep -fl 关键字'` 找出来再结束 |
| 配置文件里的标记不成对 | 只剩开始标记、没有结束标记时，重跑脚本会把标记后面的内容全部删掉 | 脚本改写前先检查标记是否成对，不成对就停下来，不改文件 |
| 后台任务和用户自己的 tmux 混在一起 | `hostrun --kill dev` 可能结束用户自己叫 `dev` 的 tmux 会话 | 后台任务改用独立的 tmux 服务（`tmux -L vmjobs`） |
| 参数以 `=` 开头 | `hostrun test a == b` 报 `= not found`：zsh 把 `==` 当成命令路径去展开 | 参数统一用单引号转义，不用 `printf %q` |
| 用符号链接进入共享目录 | 在 `~/code`（指向共享目录的符号链接）下运行 hostrun，报「宿主机看不到」 | 换算路径前先解析符号链接 |
| SSH 下的环境变量不全 | 只有 PATH 和终端里一致，Homebrew 镜像、conda 等变量没带上，`brew install` 走了默认源 | 依赖这些变量的命令用 `hostrun 'zsh -lic "命令"'` |
| 管理子命令和真实命令重名 | 早期的 `hostrun ls -la` 被当成「列出后台任务」 | 管理功能统一改成 `--ls`、`--log` 这类以 `--` 开头的参数 |
| 通过 stdin 把脚本传给 `bash -s` | 脚本里的子进程读 stdin 时，会把后面的脚本吞掉 | 脚本用 base64 编码后，通过命令行参数传过去 |
| Homebrew 的依赖关系记录不全 | `brew deps` 没列出 node 实际链接的库，手动按清单删会把 node 弄坏 | 只卸载顶层的包，再运行 `brew autoremove` |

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
- 删除 `~/.zshenv` 中 `claude-vm-hostrun` 标记之间的内容。如果不再需要，运行 `sudo launchctl config user umask 022` 恢复默认值。

在宿主机上：
- 删除 `~/.zshenv` 中 `claude-vm-hostrun` 标记之间的内容。
- 删除 `~/.ssh/authorized_keys` 里注释为 `claude-vm-hostrun:<虚拟机名>` 的那一行。
- 不需要的话执行 `brew uninstall tmux`，并删除 `~/.cache/vmjobs`。
