# claude-vm-hostrun

这个项目是「Claude 在虚拟机里运行、重活交给物理宿主机执行」的配置方案。

- 用户要求在一台虚拟机上配置或复刻这套方案时：按 `REPLICATE.md` 一步步执行。
- 修改本项目时：脚本要兼容 macOS 自带的 `/bin/bash` 3.2，所以不能用关联数组、`${var@Q}`、`mapfile`。脚本必须能重复运行，只改动 `claude-vm-hostrun` 标记之间的内容，不能覆盖用户已有的配置。
- 改完脚本后，运行 `bash scripts/verify.sh` 做端到端自检。
