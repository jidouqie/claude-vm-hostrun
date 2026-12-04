#!/bin/bash
# claude-vm-hostrun：虚拟机端一键配置。在虚拟机里运行，可以重复运行。
# 第一次运行：探测宿主机、生成密钥、写 ssh 别名；如果宿主机还没装公钥，打印安装方法后以退出码 2 结束。
# 装好公钥后再运行一次：配置宿主机（tmux、PATH），安装 hostrun，写入 ~/.claude/CLAUDE.md，最后自检。
#
# 退出码：0 完成；1 参数或环境问题；2 需要用户把公钥装到宿主机；3 宿主机 SSH（远程登录）不通
set -u

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$SCRIPT_DIR/.." && pwd)

ALIAS="host"
HOST_IP=""
HOST_USER=""
SHARE_ROOT="/Volumes/My Shared Files/Home"
WRITE_CLAUDE_MD=1
FORCE=0

usage() {
  cat <<EOF
用法：bash setup-vm.sh [选项]

  --alias NAME       ssh 别名，默认 host
  --host-ip IP       宿主机 IP，默认取虚拟机默认网关所在网段的 .2（Parallels 共享网络的宿主机地址）
  --host-user NAME   宿主机登录用户名，默认从共享主目录里的 shell 配置推断
  --share PATH       宿主机主目录在虚拟机里的挂载路径，默认 "/Volumes/My Shared Files/Home"
  --no-claude-md     不改写 ~/.claude/CLAUDE.md
  --force            不是虚拟机也继续
  -h, --help         显示帮助
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --alias) ALIAS="$2"; shift 2 ;;
    --host-ip) HOST_IP="$2"; shift 2 ;;
    --host-user) HOST_USER="$2"; shift 2 ;;
    --share) SHARE_ROOT="${2%/}"; shift 2 ;;
    --no-claude-md) WRITE_CLAUDE_MD=0; shift ;;
    --force) FORCE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数：$1" >&2; usage >&2; exit 1 ;;
  esac
done

step() { printf '\n== %s\n' "$*"; }
ok()   { printf '   ✓ %s\n' "$*"; }
die()  { local code=$1; shift; printf '   ✗ %s\n' "$*" >&2; exit "$code"; }

# 把 BLOCK_FILE 的内容（含首尾标记行）写进 FILE：已有同标记段则原地替换，没有则追加到末尾
replace_block() {
  local file=$1 begin=$2 end=$3 block_file=$4 tmp
  local nb ne
  mkdir -p "$(dirname "$file")"
  touch "$file"
  # 标记必须成对：只有开始标记、没有结束标记时，awk 会把后面的内容全部当成旧段落删掉
  nb=$(grep -cxF -- "$begin" "$file"); ne=$(grep -cxF -- "$end" "$file")
  if [ "$nb" != "$ne" ] || [ "$nb" -gt 1 ]; then
    die 1 "$file 里的 claude-vm-hostrun 标记不成对（开始 $nb 个，结束 $ne 个）。为避免误删你的配置，没有改动这个文件；请手动修好或删掉残留的标记行后重跑。"
  fi
  tmp=$(mktemp)
  awk -v b="$begin" -v e="$end" -v cf="$block_file" '
    $0 == b { while ((getline l < cf) > 0) print l; skip = 1; found = 1; next }
    skip && $0 == e { skip = 0; next }
    !skip { print }
    END {
      if (!found) {
        if (NR > 0) print ""
        while ((getline l < cf) > 0) print l
      }
    }' "$file" > "$tmp" && cat "$tmp" > "$file"
  rm -f "$tmp"
}

# ---------------------------------------------------------------- 1. 环境
step "检查虚拟机环境"
if [ "$(sysctl -n kern.hv_vmm_present 2>/dev/null)" != "1" ] && [ $FORCE -eq 0 ]; then
  die 1 "这台机器看起来不是虚拟机（kern.hv_vmm_present≠1）。确定要继续请加 --force。"
fi
ok "虚拟机：$(sysctl -n machdep.cpu.brand_string)"
[ -d "$SHARE_ROOT" ] || die 1 "找不到共享的宿主机主目录：$SHARE_ROOT。请在 Parallels 的「共享」里开启主目录共享，或用 --share 指定路径。"
ls "$SHARE_ROOT" >/dev/null 2>&1 || die 1 "无法读取 $SHARE_ROOT（如果在 Claude Code 里运行，可能是沙箱拦截，需要关闭沙箱重试）"
ok "共享主目录：$SHARE_ROOT"

# ---------------------------------------------------------------- 2. 宿主机 IP
step "探测宿主机"
if [ -z "$HOST_IP" ]; then
  GW=$(route -n get default 2>/dev/null | awk '/gateway:/{print $2}')
  [ -n "$GW" ] || die 1 "取不到默认网关，请用 --host-ip 指定宿主机 IP"
  HOST_IP="${GW%.*}.2"
fi
VM_IP=$(ipconfig getifaddr "$(route -n get default 2>/dev/null | awk '/interface:/{print $2}')" 2>/dev/null || true)
if ! nc -z -G 3 "$HOST_IP" 22 >/dev/null 2>&1; then
  die 3 "连不上 $HOST_IP:22。请在宿主机打开「系统设置 → 通用 → 共享 → 远程登录」，点 ⓘ 勾选「允许远程用户完全磁盘访问」，然后重新运行本脚本。（IP 不对的话用 --host-ip 指定）"
fi
ok "宿主机 SSH：$HOST_IP:22 可连接（本机 ${VM_IP:-未知}）"

# ---------------------------------------------------------------- 3. 宿主机用户名
if [ -z "$HOST_USER" ]; then
  HOST_USER=$(cd "$SHARE_ROOT" 2>/dev/null && cat .zshrc .zprofile .bash_profile .bashrc .zshenv .ssh/config .profile 2>/dev/null \
    | grep -oE '/Users/[A-Za-z0-9._-]+' | sed 's#/Users/##' | grep -vxE 'Shared|Guest' \
    | sort | uniq -c | sort -rn | awk 'NR==1{print $2}')
  [ -n "$HOST_USER" ] || die 1 "推断不出宿主机用户名，请用 --host-user 指定（宿主机上运行 whoami 可以看到）"
  ok "宿主机用户名（推断）：$HOST_USER"
else
  ok "宿主机用户名：$HOST_USER"
fi

# ---------------------------------------------------------------- 4. 密钥
step "SSH 密钥与别名"
mkdir -p ~/.ssh && chmod 700 ~/.ssh
KEY="$HOME/.ssh/id_${ALIAS}"
VM_NAME=$(scutil --get LocalHostName 2>/dev/null || hostname -s)
if [ -f "$KEY" ]; then
  ok "沿用已有密钥 $KEY"
else
  ssh-keygen -q -t ed25519 -N "" -f "$KEY" -C "claude-vm-hostrun:$VM_NAME" || die 1 "生成密钥失败"
  ok "生成密钥 $KEY"
fi
chmod 600 "$KEY"

# ---------------------------------------------------------------- 5. ~/.ssh/config
SSH_BEGIN="# >>> claude-vm-hostrun:$ALIAS >>>"
SSH_END="# <<< claude-vm-hostrun:$ALIAS <<<"
touch ~/.ssh/config && chmod 600 ~/.ssh/config
if awk -v b="$SSH_BEGIN" -v e="$SSH_END" -v a="$ALIAS" '
     $0==b{s=1} $0==e{s=0;next} !s && tolower($1)=="host" { for(i=2;i<=NF;i++) if($i==a) f=1 } END{exit !f}' ~/.ssh/config; then
  echo "   ! ~/.ssh/config 里已有手写的 'Host $ALIAS'，保留不动。若想交给本脚本管理，删掉那段后重跑。"
else
  B=$(mktemp)
  cat > "$B" <<EOF
$SSH_BEGIN
Host $ALIAS
    HostName $HOST_IP
    User $HOST_USER
    IdentityFile $KEY
    IdentitiesOnly yes
    StrictHostKeyChecking accept-new
    ServerAliveInterval 30
    ControlMaster auto
    ControlPath ~/.ssh/cm-%r@%h:%p
    ControlPersist 10m
$SSH_END
EOF
  replace_block ~/.ssh/config "$SSH_BEGIN" "$SSH_END" "$B"
  rm -f "$B"
  ok "~/.ssh/config 已写入别名 $ALIAS → $HOST_USER@$HOST_IP"
fi

# ---------------------------------------------------------------- 6. 免密测试
step "测试免密登录"
SSH_ERR=$(ssh -o BatchMode=yes -o ConnectTimeout=5 "$ALIAS" true 2>&1 >/dev/null)
if [ $? -ne 0 ]; then
  case "$SSH_ERR" in
    *"Permission denied"*) ;;
    *) die 3 "ssh $ALIAS 连接失败，原因不是缺公钥：$SSH_ERR" ;;
  esac
  PUB=$(cat "$KEY.pub")
  printf '\n   宿主机拒绝了登录（用户名 %s）。通常是因为还没装这台虚拟机的公钥。\n' "$HOST_USER"
  printf '   如果用户名不对，请用 --host-user 指定正确的宿主机用户名后重跑。\n'
  printf '   用户名没错的话，请任选一种方式安装公钥，装好后重新运行本脚本：\n\n'
  # 开头多写一个空行：authorized_keys 末尾没有换行时，新公钥不会和上一行粘在一起
  if [ -f "$SHARE_ROOT/.ssh/authorized_keys" ]; then
    printf '   在【虚拟机】终端里执行（通过共享目录追加到宿主机）：\n'
    printf '     { echo; cat "%s.pub"; } >> "%s/.ssh/authorized_keys"\n\n' "$KEY" "$SHARE_ROOT"
    printf '   或者在【宿主机】终端里执行：\n'
  else
    # 宿主机还没有 authorized_keys：从虚拟机新建的文件在宿主机上归 root，sshd 读不了，所以只能在宿主机上建
    printf '   在【宿主机】终端里执行：\n'
  fi
  printf "     mkdir -p ~/.ssh && chmod 700 ~/.ssh && { echo; echo '%s'; } >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys\n\n" "$PUB"
  printf '   （宿主机通常关闭了密码登录，ssh-copy-id 一般用不了。）\n'
  exit 2
fi
ok "ssh $ALIAS 免密登录成功"

# ---------------------------------------------------------------- 7. 宿主机端配置
step "配置宿主机（tmux、PATH、日志目录）"
# 用 base64 通过命令行传脚本，而不是走 stdin：脚本里的子进程（交互 zsh、brew）读 stdin 时不会吞掉后面的脚本
HOST_B64=$(base64 < "$SCRIPT_DIR/setup-host.sh" | tr -d '\n')
HOST_OUT=$(ssh "$ALIAS" "bash -c \"\$(printf %s $HOST_B64 | base64 --decode)\" setup-host" < /dev/null) || { printf '%s\n' "$HOST_OUT" | sed 's/^/   /'; die 1 "宿主机端配置失败"; }
printf '%s\n' "$HOST_OUT" | grep '^\[setup-host\]' | sed 's/^\[setup-host\] /   · /'
HOST_HOME=$(printf '%s\n' "$HOST_OUT" | sed -n 's/^HOST_HOME=//p')
HOST_SPEC=$(printf '%s\n' "$HOST_OUT" | sed -n 's/^HOST_SPEC=//p')
[ -n "$HOST_HOME" ] || die 1 "没拿到宿主机主目录"
ok "宿主机：$HOST_SPEC；主目录 $HOST_HOME"

# ---------------------------------------------------------------- 8. hostrun
step "安装 hostrun"
CONF_DIR="$HOME/.config/claude-vm-hostrun"
mkdir -p "$CONF_DIR"
{
  printf 'HOST_ALIAS=%q\n' "$ALIAS"
  printf 'HOST_IP=%q\n' "$HOST_IP"
  printf 'HOST_HOME=%q\n' "$HOST_HOME"
  printf 'SHARE_ROOT=%q\n' "$SHARE_ROOT"
  printf 'REPO=%q\n' "$REPO"
} > "$CONF_DIR/env"
mkdir -p "$HOME/.local/bin"
cp "$SCRIPT_DIR/hostrun" "$HOME/.local/bin/hostrun" && chmod +x "$HOME/.local/bin/hostrun"
ok "已安装 ~/.local/bin/hostrun，配置在 $CONF_DIR/env"
case ":$PATH:" in
  *":$HOME/.local/bin:"*) ;;
  *)
    B=$(mktemp)
    printf '%s\n%s\n%s\n' '# >>> claude-vm-hostrun >>>' 'export PATH="$HOME/.local/bin:$PATH"' '# <<< claude-vm-hostrun <<<' > "$B"
    replace_block "$HOME/.zshrc" '# >>> claude-vm-hostrun >>>' '# <<< claude-vm-hostrun <<<' "$B"
    rm -f "$B"
    ok "已把 ~/.local/bin 加进 ~/.zshrc 的 PATH（新开的终端生效）"
    ;;
esac

# ---------------------------------------------------------------- 8b. 共享目录权限
# 虚拟机在共享目录里新建的文件，在宿主机上归 root 所有（Parallels 的行为）。
# 宿主机用户在 staff 组里，所以只要新文件对组可写（umask 002），宿主机就能照常读写、新建和删除。
step "共享目录权限（umask 002）"
B=$(mktemp)
printf '%s\n%s\n%s\n%s\n' '# >>> claude-vm-hostrun >>>' \
  '# 在共享目录里新建的文件到了宿主机上归 root 所有；组可写，宿主机用户（staff 组）才能继续读写。' \
  'umask 002' '# <<< claude-vm-hostrun <<<' > "$B"
replace_block "$HOME/.zshenv" '# >>> claude-vm-hostrun >>>' '# <<< claude-vm-hostrun <<<' "$B"
rm -f "$B"
ok "终端和 shell 命令：已在 ~/.zshenv 设置 umask 002"
NEED_LAUNCHD_UMASK=0
LAUNCHD_PLIST=/private/var/db/com.apple.xpc.launchd/config/user.plist
LAUNCHD_UMASK=$(plutil -extract Umask raw -o - "$LAUNCHD_PLIST" 2>/dev/null || true)
BOOT_SEC=$(sysctl -n kern.boottime 2>/dev/null | sed -n 's/.*{ sec = \([0-9]*\),.*/\1/p')
if [ "$LAUNCHD_UMASK" = "2" ] && [ "$(stat -f %m "$LAUNCHD_PLIST" 2>/dev/null || echo 0)" -gt "${BOOT_SEC:-0}" ]; then
  NEED_LAUNCHD_UMASK=2
  echo "   ! 图形界面 App 的 umask 002 已经设置，但设置之后还没有重启虚拟机，现在还没生效。"
elif [ "$LAUNCHD_UMASK" = "2" ]; then
  ok "图形界面 App（含 Claude）：已通过 launchd 设置 umask 002"
else
  NEED_LAUNCHD_UMASK=1
  echo "   ! 图形界面 App（含 Claude 桌面版的文件读写工具）还没有设置 umask 002。"
  echo "     请在【虚拟机】终端里运行下面这条（需要输入虚拟机的登录密码），然后重启虚拟机："
  echo "       sudo launchctl config user umask 002"
fi

# ---------------------------------------------------------------- 9. CLAUDE.md
if [ $WRITE_CLAUDE_MD -eq 1 ]; then
  step "写入全局规则 ~/.claude/CLAUDE.md"
  MD_BEGIN='<!-- >>> claude-vm-hostrun >>> -->'
  MD_END='<!-- <<< claude-vm-hostrun <<< -->'
  B=$(mktemp)
  {
    echo "$MD_BEGIN"
    VM_IP="${VM_IP:-未知}" VM_USER="$(id -un)" HOST_IP="$HOST_IP" HOST_USER="$HOST_USER" \
    HOST_HOME="$HOST_HOME" HOST_SPEC="$HOST_SPEC" HOST_ALIAS="$ALIAS" SHARE_ROOT="$SHARE_ROOT" REPO="$REPO" \
      perl -pe 's/\{\{(\w+)\}\}/exists $ENV{$1} ? $ENV{$1} : "{{$1}}"/ge' "$REPO/templates/CLAUDE.md.tmpl"
    echo "$MD_END"
  } > "$B"
  replace_block "$HOME/.claude/CLAUDE.md" "$MD_BEGIN" "$MD_END" "$B"
  rm -f "$B"
  ok "已更新（只改动 claude-vm-hostrun 标记之间的内容）"
fi

# ---------------------------------------------------------------- 10. 自检
step "端到端自检"
PATH="$HOME/.local/bin:$PATH" bash "$SCRIPT_DIR/verify.sh" || exit 1

printf '\n全部完成。以后在虚拟机里用 hostrun（或 ssh %s）把重活交给宿主机。\n' "$ALIAS"
if [ $NEED_LAUNCHD_UMASK -eq 1 ]; then
  printf '还差一步：在虚拟机终端运行 sudo launchctl config user umask 002，然后重启虚拟机。\n'
elif [ $NEED_LAUNCHD_UMASK -eq 2 ]; then
  printf '还差一步：重启虚拟机，让图形界面 App 的 umask 002 生效。\n'
fi
printf '建议现在给虚拟机拍一个 Parallels 快照，作为干净的基线。\n'
