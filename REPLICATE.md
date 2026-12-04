# 复刻指南（写给虚拟机里的 Claude）

> 宿主机已经配好过这套方案、现在只是要接一台新虚拟机：看更短的 [NEW-VM.md](NEW-VM.md)。这份文档是第一次搭建时用的详细步骤。

目标：让这台虚拟机里的 Claude，把耗时、吃 CPU、占内存的工作通过 SSH 交给物理宿主机执行，自己只负责读代码、改代码这类轻量工作。
做完后，`~/.claude/CLAUDE.md` 里会有一段核心规则，`~/.claude/skills/` 里会多一个 `claude-vm-hostrun` skill，以后每个会话都会遵守。

下文的 `$REPO` 指本项目在虚拟机里的路径，通常是 `/Volumes/My Shared Files/Home/code/claude-vm-hostrun`。

## 0. 先确认环境

```bash
sysctl -n machdep.cpu.brand_string      # 带 "(Virtual)" 才是虚拟机
ls "/Volumes/My Shared Files/Home"      # 能列出宿主机主目录，说明共享已开启
```

- 如果不是虚拟机：停下来问用户。
- 如果看不到 `/Volumes/My Shared Files/Home`：问用户共享了哪些目录、挂载在哪里。只共享了部分目录时，后面运行脚本要加 `--share '' --host-user 宿主机用户名 --map 虚拟机路径=宿主机路径`（可以写多个 `--map`）。完全没有共享目录时，请用户在虚拟机软件里开启共享。
- 这个 `ls` 以及后面访问宿主机的命令，可能会被 Claude Code 的沙箱拦住（报错类似 `No route to host` 或 `Operation not permitted`）。这时需要关闭沙箱重新运行，这是预期内的情况。

## 1. 第一次运行配置脚本

```bash
bash "$REPO/scripts/setup-vm.sh"
```

脚本会自动探测宿主机 IP、宿主机用户名和共享目录，生成专用密钥，并写好 `~/.ssh/config` 里的 `host` 别名。
探测不出来时会报错并说明要传哪个参数，比如 `--host-user 名字`、`--host-ip 地址`。可以用 `--help` 查看全部参数。
重复运行时不用再传参数，脚本会沿用上一次的设置。

**运行结果分三种情况：**

- **退出码 3**：连不上宿主机的 SSH。如果报的是 22 端口不通，请用户在宿主机上打开「系统设置 → 通用 → 共享 → 远程登录」，再点 ⓘ 勾选「允许远程用户完全磁盘访问」。这是宿主机的安全设置，必须由用户本人操作。如果报的是别的 SSH 错误，按错误信息处理。
- **退出码 2**：宿主机拒绝了登录，通常是还没装这台虚拟机的公钥。脚本会打印它用的宿主机用户名和安装方法。
  - 先核对用户名：不对的话用 `--host-user` 重跑。
  - 安装方法**原样转告用户，由用户自己执行**。往宿主机 `authorized_keys` 写东西会改动宿主机的登录授权，Claude 不要自己动手追加。
  - 宿主机通常关闭了密码登录，所以 `ssh-copy-id` 一般会失败，不要建议用它。
  - 用户说装好以后，进入第 2 步。
- **退出码 0**：已经全部完成，跳到第 3 步。

## 2. 第二次运行同一条命令

```bash
bash "$REPO/scripts/setup-vm.sh"
```

这一次脚本会：

1. 通过 SSH 在宿主机上执行 `setup-host.sh`：没有 tmux 就用 Homebrew 装上；把宿主机终端里的 PATH 和环境变量存成快照，写进 `~/.zshenv` 里带标记的一段；建好 `~/.cache/vmjobs`。
2. 把 `hostrun` 装到虚拟机的 `~/.local/bin`。
3. 在虚拟机的 `~/.zshenv` 里设置 `umask 002`。原因是虚拟机在共享目录里新建的文件到了宿主机上归 root 所有，必须对组可写，宿主机用户才能继续读写。
4. 用 `templates/` 里的模板生成核心规则和 skill，分别写进虚拟机的 `~/.claude/CLAUDE.md`（只改动带标记的那一段）和 `~/.claude/skills/claude-vm-hostrun/SKILL.md`。
5. 照宿主机上的清单运行 `hostrun --sync`，把以前链接过的 skill、建过的转发命令接上（第一次搭建时清单是空的）。
6. 运行 `verify.sh` 做端到端自检。

如果输出里提示还没设置 launchd 的 umask，请用户在虚拟机终端里运行 `sudo launchctl config user umask 002` 并重启虚拟机。这条命令需要虚拟机密码，**由用户本人执行**。不做这一步的话，Claude 桌面版用文件工具新建的文件，宿主机将改不了。

如果脚本报「标记不成对」：某个配置文件里的 claude-vm-hostrun 标记被改坏了。脚本为了不误删内容，没有动那个文件。看一下那个文件，删掉残留的标记行（先告诉用户），再重跑。

## 2.4 把虚拟机里已有的 skill 搬到宿主机（问用户）

这套方案里 skill 放在宿主机的 skill 库（`~/.agents/skills`），虚拟机里只放链接。先预览：

```bash
bash "$REPO/scripts/migrate-skills.sh"
```

把预览结果告诉用户，同意后加 `--apply` 执行。它会先备份宿主机的 skill 库，虚拟机里原来的目录移到废纸篓。

## 2.5 钥匙串（问用户）

问用户要不要打开钥匙串模式：打开后，`gh`、`lark-cli` 这类把登录凭据存在宿主机钥匙串里的工具，通过 `hostrun` 也能用；代价是 `hostrun` 的任务能读宿主机钥匙串里不需要弹窗确认的凭据。用户同意的话：

```bash
bash "$REPO/scripts/setup-vm.sh" --keychain on
```

不要为了解锁钥匙串去保存或使用用户的密码。

## 3. 自检

```bash
bash "$REPO/scripts/verify.sh"
```

全部显示 `OK`，才算完成。自检会确认这几件事：

- 能免密登录宿主机，命令确实跑在物理 CPU 上（CPU 名称里没有 `(Virtual)`）。
- 宿主机上能直接找到 tmux。
- 路径换算、工作目录、退出码、参数转义、标准输入都正确。
- 虚拟机新建的文件，宿主机能写入。
- 后台任务能正常运行，产物会出现在虚拟机的共享目录里。
- 前台命令被中断后任务继续运行，并且能用 `--attach` 接回。

## 4. 告诉用户

用两三句话说明：
- 宿主机 IP 和用户名是什么。
- 以后重活会自动走宿主机；宿主机上的事 Claude 会自己做，不会让用户去宿主机上运行命令。
- 新建项目、`git init`、`git clone` 会放到宿主机上做（原因见 README 的「共享目录的文件权限」）。
- 建议现在给虚拟机拍一个快照，作为干净的基线。

规则和 skill 在新开的会话里才会生效。当前会话接下来的工作，按 `templates/CLAUDE.md.tmpl` 里的规则做。

## 注意

- 多台虚拟机可以共用同一台宿主机。每台虚拟机有自己的一把密钥，公钥注释是 `claude-vm-hostrun:<虚拟机名>`，方便以后单独撤销。
- 宿主机上已有的 `~/.zshenv` 和虚拟机上已有的 `~/.ssh/config`、`~/.zshrc`、`~/.claude/CLAUDE.md` 都不会被覆盖，脚本只维护标记之间的那一段。
- 环境变量快照会把用户在宿主机 `~/.zshrc` 里导出的变量写进宿主机的 `~/.zshenv`。如果用户在意，提前说明。
- 只在 Parallels 上实测过。其他虚拟机软件上探测不对时，用 `--host-ip`、`--share`、`--map` 手动指定。
