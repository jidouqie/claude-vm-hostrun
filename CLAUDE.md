# claude-vm-hostrun

这个项目是「Claude 在虚拟机里运行、重活交给物理宿主机执行」的配置方案。

- 用户要求在一台虚拟机上配置或复刻这套方案时：按 `REPLICATE.md` 一步步执行。
- 修改本项目时：脚本要兼容 macOS 自带的 `/bin/bash` 3.2，所以不能用关联数组、`${var@Q}`、`mapfile`。脚本必须能重复运行，只改动 `claude-vm-hostrun` 标记之间的内容，不能覆盖用户已有的配置。
- 改完脚本后，运行 `bash scripts/verify.sh` 做端到端自检。
- 这个项目的目的，是让 Claude 拥有完整的宿主机操作能力。宿主机上的事一律自己用 `hostrun` 或 `ssh host` 做，不要把命令交给用户去运行。SSH 下失败时先找替代路径，例如 git 推送走 GitHub SSH 密钥。只有输入密码、图形界面授权、改系统安全设置、改 authorized_keys 这几类才交给用户。详见 README 的「踩过的坑」。
