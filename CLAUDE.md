# claude-vm-hostrun

这个项目是「Claude 在虚拟机里运行、重活交给物理宿主机执行」的配置方案。

- 用户要求把一台新虚拟机接上已经配好的宿主机时：按 `NEW-VM.md` 执行。第一次搭建这套方案时：按 `REPLICATE.md` 执行。
- 这个项目的目的，是让 Claude 拥有完整的宿主机操作能力。宿主机上的事一律自己用 `hostrun` 或 `ssh host` 做，不要把命令交给用户去运行。SSH 下失败时先找替代路径，例如 git 推送走 GitHub SSH 密钥。只有输入密码、图形界面授权、改系统安全设置、改 authorized_keys 这几类才交给用户。详见 README 的「踩过的坑」。

## 修改本项目时

- 脚本要兼容 macOS 自带的 `/bin/bash` 3.2：不能用关联数组、`${var@Q}`、`mapfile`；`set -u` 下展开可能为空的数组要写成 `${arr[@]+"${arr[@]}"}`。
- 变量后面紧跟中文或中文标点时，一律写成 `${变量}`。UTF-8 环境下 bash 3.2 和 zsh 会把后面的字符当成变量名的一部分。
- 脚本必须能重复运行，只改动 `claude-vm-hostrun` 标记之间的内容，不能覆盖用户已有的配置。
- `scripts/hostrun` 里 `read … <<'ZSH'` 那一段是在宿主机上用 zsh 执行的，其余部分是在虚拟机上用 bash 执行的。
- 模板里的 `{{名字}}` 由 `setup-vm.sh` 的 `render` 替换；新增占位符时两边都要改。
- 改完后依次运行（都要通过）：
  1. `hostrun bash tests/test-local.sh`：本地测试和 shellcheck。
  2. `bash scripts/setup-vm.sh`：把新版本装到这台虚拟机，最后会自动跑 `scripts/verify.sh` 端到端自检。
- 新发现的坑记进 README 的「踩过的坑」。
