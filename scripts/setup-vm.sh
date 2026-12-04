#!/bin/bash
# claude-vm-hostrun：虚拟机端一键配置。在虚拟机里运行，可以重复运行。
# 第一次运行：探测宿主机、生成密钥、写 ssh 别名；如果宿主机还没装公钥，打印安装方法后以退出码 2 结束。
# 装好公钥后再运行一次：配置宿主机（tmux、PATH、环境变量），安装 hostrun，写入全局规则和 skill，最后自检。
# 重复运行时会沿用上一次的参数（别名、宿主机用户名、共享目录），宿主机 IP 每次重新探测。
#
# 退出码：0 完成；1 参数或环境问题；2 需要用户把公钥装到宿主机；3 宿主机 SSH（远程登录）不通
set -u

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$SCRIPT_DIR/.." && pwd)
CONF_DIR="$HOME/.config/claude-vm-hostrun"
DEFAULT_SHARE="/Volumes/My Shared Files/Home"

ALIAS=""
HOST_IP=""
HOST_USER=""
SHARE_ROOT=""; SHARE_SET=0
MAPS=(); MAPS_SET=0
KEYCHAIN=""
VM_NAME_ARG=""
WATCHDOG=""
WRITE_CLAUDE_MD=1
FORCE=0

usage() {
  cat <<EOF
用法：bash setup-vm.sh [选项]

  --alias NAME       ssh 别名，默认 host
  --host-ip IP       宿主机 IP。默认自动探测：先试默认网关所在网段的 .2（Parallels 共享网络），再试网关本身（UTM、Tart 等）
  --host-user NAME   宿主机登录用户名，默认从共享主目录里的 shell 配置推断
  --share PATH       宿主机主目录在虚拟机里的挂载路径，默认 "$DEFAULT_SHARE"；
                     没有共享整个主目录时传空字符串：--share ''
  --map VM=HOST      额外的共享目录：虚拟机路径=宿主机路径，可以写多次。
                     例如只共享了 code 目录：--share '' --map "/Volumes/My Shared Files/code=/Users/me/code"
  --clear-maps       清掉以前用 --map 设置的额外共享目录
  --watchdog on|off  共享目录自动修复的定时任务。打开后，虚拟机里每两分钟核对一次共享目录，
                     发现因为缓存过期而看不到的文件就自动刷新。默认不启用；设置过一次之后会记住
  --vm-name NAME     这台虚拟机的名字，默认用系统的主机名。多台虚拟机共用一台宿主机时，
                     给每台起不同的名字（从同一个镜像克隆出来的虚拟机主机名是一样的）
  --keychain on|off  让 hostrun 的任务能读宿主机的钥匙串（gh、lark-cli 等的登录状态）。
                     做法是让任务用的 tmux 服务运行在宿主机的桌面登录会话里。
                     默认不启用；设置过一次之后会记住，不写这个参数时沿用上次
  --no-claude-md     不改写 ~/.claude/CLAUDE.md，也不安装 skill
  --force            不是虚拟机也继续
  -h, --help         显示帮助

不带参数重复运行时，沿用上一次的别名、用户名和共享目录设置。
EOF
}

step() { printf '\n== %s\n' "$*"; }
ok()   { printf '   ✓ %s\n' "$*"; }
die()  { local code=$1; shift; printf '   ✗ %s\n' "$*" >&2; exit "$code"; }
need() { [ $# -ge 2 ] || die 1 "$1 后面缺少参数"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --alias) need "$@"; ALIAS="$2"; shift 2 ;;
    --host-ip) need "$@"; HOST_IP="$2"; shift 2 ;;
    --host-user) need "$@"; HOST_USER="$2"; shift 2 ;;
    --share) need "$@"; SHARE_ROOT="${2%/}"; SHARE_SET=1; shift 2 ;;
    --map)
      need "$@"
      case "$2" in /*=/*) ;; *) die 1 "--map 的格式是 虚拟机路径=宿主机路径，两边都要是绝对路径：$2" ;; esac
      MAPS[${#MAPS[@]}]="$2"; MAPS_SET=1; shift 2 ;;
    --clear-maps) MAPS=(); MAPS_SET=1; shift ;;
    --watchdog)
      need "$@"
      case "$2" in on|off) WATCHDOG="$2" ;; *) die 1 "--watchdog 后面要写 on 或 off：$2" ;; esac
      shift 2 ;;
    --vm-name)
      need "$@"
      case "$2" in ""|*[!A-Za-z0-9_-]*) die 1 "--vm-name 只能包含字母、数字、_ 和 -：$2" ;; esac
      VM_NAME_ARG="$2"; shift 2 ;;
    --keychain)
      need "$@"
      case "$2" in on|off) KEYCHAIN="$2" ;; *) die 1 "--keychain 后面要写 on 或 off：$2" ;; esac
      shift 2 ;;
    --no-claude-md) WRITE_CLAUDE_MD=0; shift ;;
    --force) FORCE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数：$1" >&2; usage >&2; exit 1 ;;
  esac
done

# ---------------------------------------------------------------- 沿用上一次的设置
P_FOUND=0; P_ALIAS=""; P_USER=""; P_SHARE=""; P_MAPS=(); P_KEYCHAIN=""; P_VM_NAME=""; P_WATCHDOG=""
load_prev() {
  local HOST_ALIAS="" HOST_IP="" HOST_HOME="" SHARE_ROOT="" REPO="" HOST_USER="" VM_NAME="" KEYCHAIN="" WATCHDOG=""
  local SHARE_MAPS
  SHARE_MAPS=()
  # shellcheck disable=SC1091
  . "$CONF_DIR/env" || return 1
  P_FOUND=1; P_ALIAS=$HOST_ALIAS; P_USER=$HOST_USER; P_SHARE=$SHARE_ROOT; P_KEYCHAIN=$KEYCHAIN; P_VM_NAME=$VM_NAME; P_WATCHDOG=$WATCHDOG
  P_MAPS=( ${SHARE_MAPS[@]+"${SHARE_MAPS[@]}"} )
}
[ -f "$CONF_DIR/env" ] && load_prev
[ -n "$ALIAS" ] || ALIAS=${P_ALIAS:-host}
HOST_USER_FROM=""
if [ -z "$HOST_USER" ] && [ -n "$P_USER" ]; then HOST_USER=$P_USER; HOST_USER_FROM="沿用上次"; fi
if [ $SHARE_SET -eq 0 ]; then
  if [ $P_FOUND -eq 1 ]; then SHARE_ROOT=$P_SHARE
  elif [ -d "$DEFAULT_SHARE" ]; then SHARE_ROOT=$DEFAULT_SHARE
  fi
fi
if [ $MAPS_SET -eq 0 ]; then MAPS=( ${P_MAPS[@]+"${P_MAPS[@]}"} ); fi
# 没指定时沿用上次；上次也没设置过就不去动宿主机上的钥匙串设置
[ -n "$KEYCHAIN" ] || KEYCHAIN=${P_KEYCHAIN:-}
# 定时任务是常驻的后台任务，要用户明确打开才装
[ -n "$WATCHDOG" ] || WATCHDOG=${P_WATCHDOG:-off}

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
if [ -z "$SHARE_ROOT" ] && [ ${#MAPS[@]} -eq 0 ]; then
  die 1 "找不到共享目录：默认的 ${DEFAULT_SHARE} 不存在。请在虚拟机软件的「共享」里开启宿主机主目录共享；如果只共享了部分目录，用 --share '' --map 虚拟机路径=宿主机路径 指定。"
fi
if [ -n "$SHARE_ROOT" ]; then
  [ -d "$SHARE_ROOT" ] || die 1 "找不到共享的宿主机主目录：${SHARE_ROOT}。请开启主目录共享，或用 --share 指定路径。"
  ls "$SHARE_ROOT" >/dev/null 2>&1 || die 1 "无法读取 ${SHARE_ROOT}（如果在 Claude Code 里运行，可能是沙箱拦截，需要关闭沙箱重试）"
  ok "共享主目录：$SHARE_ROOT"
fi
i=0
while [ $i -lt ${#MAPS[@]} ]; do
  m=${MAPS[$i]}; i=$((i + 1))
  v=${m%%=/*}
  [ -d "$v" ] || die 1 "--map 里的虚拟机路径不存在：$v"
  ok "共享目录：$v ⇔ /${m#*=/}"
done

# ---------------------------------------------------------------- 2. 宿主机 IP
step "探测宿主机"
VM_IP=$(ipconfig getifaddr "$(route -n get default 2>/dev/null | awk '/interface:/{print $2}')" 2>/dev/null || true)
if [ -z "$HOST_IP" ]; then
  GW=$(route -n get default 2>/dev/null | awk '/gateway:/{print $2}')
  [ -n "$GW" ] || die 1 "取不到默认网关，请用 --host-ip 指定宿主机 IP"
  # Parallels 共享网络：宿主机是网段里的 .2。UTM、Tart 等基于 Apple 虚拟化框架的 NAT：宿主机就是网关
  for c in "${GW%.*}.2" "$GW"; do
    if nc -z -G 3 "$c" 22 >/dev/null 2>&1; then HOST_IP=$c; break; fi
  done
  [ -n "$HOST_IP" ] || die 3 "${GW%.*}.2 和 $GW 的 22 端口都连不上。请在宿主机打开「系统设置 → 通用 → 共享 → 远程登录」，点 ⓘ 勾选「允许远程用户完全磁盘访问」，然后重新运行本脚本。（宿主机在别的地址的话用 --host-ip 指定）"
elif ! nc -z -G 3 "$HOST_IP" 22 >/dev/null 2>&1; then
  die 3 "连不上 $HOST_IP:22。请在宿主机打开「系统设置 → 通用 → 共享 → 远程登录」，点 ⓘ 勾选「允许远程用户完全磁盘访问」，然后重新运行本脚本。"
fi
ok "宿主机 SSH：$HOST_IP:22 可连接（本机 ${VM_IP:-未知}）"

# ---------------------------------------------------------------- 3. 宿主机用户名
if [ -z "$HOST_USER" ]; then
  [ -n "$SHARE_ROOT" ] || die 1 "没有共享宿主机主目录，推断不出宿主机用户名，请用 --host-user 指定（宿主机上运行 whoami 可以看到）"
  HOST_USER=$(cd "$SHARE_ROOT" 2>/dev/null && cat .zshrc .zprofile .bash_profile .bashrc .zshenv .ssh/config .profile 2>/dev/null \
    | grep -oE '/Users/[A-Za-z0-9._-]+' | sed 's#/Users/##' | grep -vxE 'Shared|Guest' \
    | sort | uniq -c | sort -rn | awk 'NR==1{print $2}')
  [ -n "$HOST_USER" ] || die 1 "推断不出宿主机用户名，请用 --host-user 指定（宿主机上运行 whoami 可以看到）"
  HOST_USER_FROM="推断"
fi
ok "宿主机用户名${HOST_USER_FROM:+（${HOST_USER_FROM}）}：$HOST_USER"

# ---------------------------------------------------------------- 4. 密钥
step "SSH 密钥与别名"
mkdir -p ~/.ssh && chmod 700 ~/.ssh
KEY="$HOME/.ssh/id_${ALIAS}"
VM_NAME=${VM_NAME_ARG:-${P_VM_NAME:-$(scutil --get LocalHostName 2>/dev/null || hostname -s)}}
ok "这台虚拟机的名字：$VM_NAME"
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
    ConnectTimeout 5
    ServerAliveInterval 30
    ControlMaster auto
    ControlPath ~/.ssh/cm-%r@%h:%p
    ControlPersist 10m
$SSH_END
EOF
  replace_block ~/.ssh/config "$SSH_BEGIN" "$SSH_END" "$B"
  rm -f "$B"
  ok "已在 ~/.ssh/config 写入别名 $ALIAS → $HOST_USER@$HOST_IP"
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
  if [ -n "$SHARE_ROOT" ] && [ -f "$SHARE_ROOT/.ssh/authorized_keys" ]; then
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
step "配置宿主机（tmux、PATH、环境变量、日志目录、钥匙串）"
# 用 base64 通过命令行传脚本，而不是走 stdin：脚本里的子进程（交互 zsh、brew）读 stdin 时不会吞掉后面的脚本
HOST_B64=$(base64 < "$SCRIPT_DIR/setup-host.sh" | tr -d '\n')
# shellcheck disable=SC2029
HOST_OUT=$(ssh "$ALIAS" "bash -c \"\$(printf %s $HOST_B64 | base64 --decode)\" setup-host${KEYCHAIN:+ --keychain $KEYCHAIN}" < /dev/null) || { printf '%s\n' "$HOST_OUT" | sed 's/^/   /'; die 1 "宿主机端配置失败"; }
printf '%s\n' "$HOST_OUT" | grep '^\[setup-host\]' | sed 's/^\[setup-host\] /   · /'
HOST_HOME=$(printf '%s\n' "$HOST_OUT" | sed -n 's/^HOST_HOME=//p')
HOST_SPEC=$(printf '%s\n' "$HOST_OUT" | sed -n 's/^HOST_SPEC=//p')
HOST_KEYCHAIN=$(printf '%s\n' "$HOST_OUT" | sed -n 's/^HOST_KEYCHAIN=//p')
if [ "$KEYCHAIN" = on ] && [ "$HOST_KEYCHAIN" != 1 ]; then
  echo "   ! 钥匙串访问没有启用成功，见上面的警告。hostrun 照常可用，只是读不到钥匙串"
fi
[ -n "$HOST_HOME" ] || die 1 "没拿到宿主机主目录"
ok "宿主机：${HOST_SPEC}；主目录 $HOST_HOME"

# ---------------------------------------------------------------- 8. hostrun
step "安装 hostrun"
mkdir -p "$CONF_DIR"
{
  printf 'HOST_ALIAS=%q\n' "$ALIAS"
  printf 'HOST_IP=%q\n' "$HOST_IP"
  printf 'HOST_USER=%q\n' "$HOST_USER"
  printf 'HOST_HOME=%q\n' "$HOST_HOME"
  printf 'SHARE_ROOT=%q\n' "$SHARE_ROOT"
  printf 'SHARE_MAPS=('
  i=0
  while [ $i -lt ${#MAPS[@]} ]; do printf ' %q' "${MAPS[$i]}"; i=$((i + 1)); done
  printf ' )\n'
  printf 'VM_NAME=%q\n' "$VM_NAME"
  printf 'KEYCHAIN=%q\n' "$KEYCHAIN"
  printf 'WATCHDOG=%q\n' "$WATCHDOG"
  printf 'REPO=%q\n' "$REPO"
} > "$CONF_DIR/env"
mkdir -p "$HOME/.local/bin"
cp "$SCRIPT_DIR/hostrun" "$HOME/.local/bin/hostrun" && chmod +x "$HOME/.local/bin/hostrun"
ok "已安装 ~/.local/bin/hostrun，配置在 $CONF_DIR/env"
case ":$PATH:" in
  *":$HOME/.local/bin:"*) ;;
  *)
    B=$(mktemp)
    # shellcheck disable=SC2016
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

# ---------------------------------------------------------------- 8c. 共享目录自动修复
# 共享目录的驱动有时会缓存过期的目录列表（实测发生在给运行中的虚拟机拍快照、虚拟机挂起后再恢复之后），宿主机上有的东西
# 虚拟机里看不到，链接进来的 skill 也跟着读不到。装一个定时任务：登录时和之后每两分钟运行一次
# hostrun --heal，发现这种情况就自动刷新。一切正常时它只花零点几秒，什么都不输出。
# 这是一个常驻的后台任务，所以默认不装，要用 --watchdog on 明确打开
step "共享目录自动修复（定时任务）"
HEAL_LABEL=com.claude-vm-hostrun.heal
HEAL_PLIST="$HOME/Library/LaunchAgents/$HEAL_LABEL.plist"
HEAL_LOG="$HOME/Library/Logs/claude-vm-hostrun-heal.log"
VM_GUI="gui/$(id -u)"
if [ "$WATCHDOG" = off ]; then
  if [ -f "$HEAL_PLIST" ]; then
    launchctl bootout "$VM_GUI/$HEAL_LABEL" >/dev/null 2>&1 || true
    rm -f -- "$HEAL_PLIST"
    ok "已卸载定时任务 $HEAL_LABEL"
  else
    echo "   · 没有启用。打开：setup-vm.sh --watchdog on；不打开的话，发现共享目录里的东西看不到时手动运行 hostrun --heal"
  fi
else
  mkdir -p "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
  B=$(mktemp)
  cat > "$B" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<!-- claude-vm-hostrun：定时检查共享目录有没有因为缓存过期而看不到的东西，有就自动刷新。卸载：setup-vm.sh --watchdog off -->
<plist version="1.0">
<dict>
  <key>Label</key><string>$HEAL_LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string><string>-c</string>
    <string>"\$HOME/.local/bin/hostrun" --heal -q >> "\$HOME/Library/Logs/claude-vm-hostrun-heal.log" 2>&amp;1</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>StartInterval</key><integer>120</integer>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
  <key>ProcessType</key><string>Background</string>
</dict>
</plist>
EOF
  if cmp -s "$B" "$HEAL_PLIST" && launchctl print "$VM_GUI/$HEAL_LABEL" >/dev/null 2>&1; then
    rm -f -- "$B"
  else
    mv "$B" "$HEAL_PLIST"
    launchctl bootout "$VM_GUI/$HEAL_LABEL" >/dev/null 2>&1 || true
    launchctl bootstrap "$VM_GUI" "$HEAL_PLIST" >/dev/null 2>&1 || echo "   ! 定时任务没有装上（launchctl bootstrap 失败）。可以手动运行 hostrun --heal"
  fi
  if launchctl print "$VM_GUI/$HEAL_LABEL" >/dev/null 2>&1; then
    ok "定时任务已启用：登录时和每两分钟检查一次，日志在 $HEAL_LOG"
  fi
fi

# ---------------------------------------------------------------- 9. 全局规则和 skill
if [ $WRITE_CLAUDE_MD -eq 1 ]; then
  step "写入全局规则 ~/.claude/CLAUDE.md，安装 skill"
  # 路径对应关系：每个共享根目录一行
  PATH_MAP=""
  if [ -n "$SHARE_ROOT" ]; then
    PATH_MAP="- \`$SHARE_ROOT/<X>\`（虚拟机） ⇔ \`$HOST_HOME/<X>\`（宿主机，也就是 \`~/<X>\`）"
  fi
  i=0
  while [ $i -lt ${#MAPS[@]} ]; do
    m=${MAPS[$i]}; i=$((i + 1))
    PATH_MAP="${PATH_MAP:+$PATH_MAP
}- \`${m%%=/*}/<X>\`（虚拟机） ⇔ \`/${m#*=/}/<X>\`（宿主机）"
  done
  if [ -n "$SHARE_ROOT" ]; then EXAMPLE_ROOT=$SHARE_ROOT; else EXAMPLE_ROOT=${MAPS[0]%%=/*}; fi
  if [ "$HOST_KEYCHAIN" = 1 ]; then
    KEYCHAIN_NOTE="- **钥匙串可用：** 通过 \`hostrun\`（包括转发命令）运行的任务能读宿主机的钥匙串，\`gh\`、\`lark-cli\` 等的登录状态和在宿主机终端里一样。直接用 \`ssh $ALIAS '…'\` 运行的命令读不到，需要钥匙串的命令一律走 \`hostrun\`。"
  else
    KEYCHAIN_NOTE="- **钥匙串不可用：** 宿主机钥匙串里的登录状态（\`gh\`、\`lark-cli\` 等）通过 SSH 读不到。用户同意的话，运行 \`setup-vm.sh --keychain on\` 打开。"
  fi

  # 用环境变量替换模板里的 {{名字}}
  render() {
    VM_IP="${VM_IP:-未知}" VM_USER="$(id -un)" HOST_IP="$HOST_IP" HOST_USER="$HOST_USER" \
    HOST_HOME="$HOST_HOME" HOST_SPEC="$HOST_SPEC" HOST_ALIAS="$ALIAS" REPO="$REPO" \
    PATH_MAP="$PATH_MAP" EXAMPLE_ROOT="$EXAMPLE_ROOT" KEYCHAIN_NOTE="$KEYCHAIN_NOTE" \
      perl -pe 's/\{\{(\w+)\}\}/exists $ENV{$1} ? $ENV{$1} : "{{$1}}"/ge' "$1"
  }

  MD_BEGIN='<!-- >>> claude-vm-hostrun >>> -->'
  MD_END='<!-- <<< claude-vm-hostrun <<< -->'
  B=$(mktemp)
  { echo "$MD_BEGIN"; render "$REPO/templates/CLAUDE.md.tmpl"; echo "$MD_END"; } > "$B"
  replace_block "$HOME/.claude/CLAUDE.md" "$MD_BEGIN" "$MD_END" "$B"
  rm -f "$B"
  ok "全局规则已更新（只改动 claude-vm-hostrun 标记之间的内容）"

  # skill：详细用法和排错，Claude 需要时才加载。这个目录完全由本脚本管理
  SKILL_DIR="$HOME/.claude/skills/claude-vm-hostrun"
  mkdir -p "$SKILL_DIR"
  render "$REPO/templates/SKILL.md.tmpl" > "$SKILL_DIR/SKILL.md"
  ok "skill 已安装：$SKILL_DIR/SKILL.md"
fi

# ---------------------------------------------------------------- 9b. 照清单接上 skill 和转发命令
# 清单在宿主机上（~/.config/claude-vm-hostrun/manifest），记录这副「身体」上有哪些 skill 和转发命令。
# 新虚拟机第一次运行到这里，就会把它们全部接上
step "照宿主机上的清单接上 skill 和转发命令"
SYNC_FAILED=0
PATH="$HOME/.local/bin:$PATH" "$HOME/.local/bin/hostrun" --sync 2>&1 | sed 's/^/   /'
[ "${PIPESTATUS[0]}" -eq 0 ] || SYNC_FAILED=1

# ---------------------------------------------------------------- 10. 自检
step "端到端自检"
PATH="$HOME/.local/bin:$PATH" bash "$SCRIPT_DIR/verify.sh" || exit 1

printf '\n全部完成。以后在虚拟机里用 hostrun（或 ssh %s）把重活交给宿主机。\n' "$ALIAS"
if [ $NEED_LAUNCHD_UMASK -eq 1 ]; then
  printf '还差一步：在虚拟机终端运行 sudo launchctl config user umask 002，然后重启虚拟机。\n'
elif [ $NEED_LAUNCHD_UMASK -eq 2 ]; then
  printf '还差一步：重启虚拟机，让图形界面 App 的 umask 002 生效。\n'
fi
if [ $SYNC_FAILED -eq 1 ]; then
  printf '提醒：清单里有几项没接上，见上面「照宿主机上的清单」那一步的提示。\n'
fi
printf '建议给虚拟机拍一个快照作为干净的基线：先把虚拟机关机再拍（给运行中的虚拟机拍快照会让共享目录的缓存过期）。\n'
