# 复刻指南（写给虚拟机里的 Claude）

目标：让这台虚拟机里的 Claude，把耗时、吃 CPU、占内存的工作通过 SSH 交给物理宿主机执行，自己只负责读代码、改代码这类轻量工作。
做完后，`~/.claude/CLAUDE.md` 里会有一段全局规则，以后每个会话都会遵守。

下文的 `$REPO` 指本项目在虚拟机里的路径，通常是 `/Volumes/My Shared Files/Home/code/claude-vm-hostrun`。

## 0. 先确认环境

```bash
sysctl -n machdep.cpu.brand_string      # 带 "(Virtual)" 才是虚拟机
ls "/Volumes/My Shared Files/Home"      # 能列出宿主机主目录，说明共享已开启
```

- 如果不是虚拟机，或者看不到共享目录：停下来，告诉用户需要在 Parallels 里开启主目录共享。
- 这个 `ls` 以及后面访问 `10.211.55.x` 的命令，可能会被 Claude Code 的沙箱拦住（报错类似 `No route to host` 或 `Operation not permitted`）。这时需要关闭沙箱重新运行，这是预期内的情况。

## 1. 第一次运行配置脚本

```bash
bash "$REPO/scripts/setup-vm.sh"
```

脚本会自动探测宿主机 IP、宿主机用户名和共享目录，生成专用密钥，并写好 `~/.ssh/config` 里的 `host` 别名。
探测不出来时会报错并说明要传哪个参数，比如 `--host-user 名字`、`--host-ip 地址`。可以用 `--help` 查看全部参数。

**运行结果分三种情况：**

- **退出码 3**：宿主机 22 端口不通。请用户在宿主机上打开「系统设置 → 通用 → 共享 → 远程登录」，再点 ⓘ 勾选「允许远程用户完全磁盘访问」。这是宿主机的安全设置，必须由用户本人操作。
- **退出码 2**：宿主机还没装这台虚拟机的公钥。脚本会打印两种安装方法，**原样转告用户，由用户自己执行**。
  - 往宿主机 `authorized_keys` 写东西会改动宿主机的登录授权，Claude 不要自己动手追加。
  - 宿主机通常关闭了密码登录，所以 `ssh-copy-id` 一般会失败，不要建议用它。
  - 用户说装好以后，进入第 2 步。
- **退出码 0**：已经全部完成，跳到第 3 步。

## 2. 第二次运行同一条命令

```bash
bash "$REPO/scripts/setup-vm.sh"
```

这一次脚本会：

1. 通过 SSH 在宿主机上执行 `setup-host.sh`：没有 tmux 就用 Homebrew 装上，在 `~/.zshenv` 里写入一段带标记的 PATH 配置，并建好 `~/.cache/vmjobs`。
2. 把 `hostrun` 装到虚拟机的 `~/.local/bin`。
3. 在虚拟机的 `~/.zshenv` 里设置 `umask 002`。原因是虚拟机在共享目录里新建的文件到了宿主机上归 root 所有，必须对组可写，宿主机用户才能继续读写。
4. 用 `templates/CLAUDE.md.tmpl` 生成规则，写进虚拟机的 `~/.claude/CLAUDE.md`。这一段带标记，重复运行只会更新这一段，不会重复追加。
5. 运行 `verify.sh` 做端到端自检。

如果输出里提示还没设置 launchd 的 umask，请用户在虚拟机终端里运行 `sudo launchctl config user umask 002` 并重启虚拟机。这条命令需要虚拟机密码，**由用户本人执行**。不做这一步的话，Claude 桌面版用文件工具新建的文件，宿主机将改不了。

## 3. 自检

```bash
bash "$REPO/scripts/verify.sh"
```

全部显示 `OK`，才算完成。自检会确认这几件事：

- 能免密登录宿主机。
- 命令确实跑在物理 CPU 上，CPU 名称里没有 `(Virtual)`。
- 宿主机上能直接找到 tmux 和 brew。
- 后台任务能正常运行，并且产物会出现在虚拟机的共享目录里。
- 虚拟机新建的文件，宿主机能写入。

## 4. 告诉用户

用两三句话说明：
- 宿主机 IP 和用户名是什么。
- 以后重活会自动走宿主机。
- 新建项目、`git init`、`git clone` 会放到宿主机上做（原因见 README 的「共享目录的文件权限」）。
- 建议现在给虚拟机拍一个 Parallels 快照，作为干净的基线。

## 注意

- 多台虚拟机可以共用同一台宿主机。每台虚拟机有自己的一把密钥，公钥注释是 `claude-vm-hostrun:<虚拟机名>`，方便以后单独撤销。
- 宿主机上已有的 `~/.zshenv` 和 `~/.ssh/config` 不会被覆盖，脚本只维护标记之间的那一段。
- 后台任务的日志都在宿主机的 `~/.cache/vmjobs/<任务名>.log`，最后一行是 `EXIT=<退出码>`。
