#!/bin/bash
# claude-vm-hostrun：宿主机端配置。在宿主机上执行（setup-vm.sh 会通过 ssh 自动调用；也可以在宿主机上直接 bash setup-host.sh）。
# 做三件事，可重复运行：
#   1. 没有 tmux 就用 Homebrew 装上（没有 Homebrew 则跳过并提示，不会自动装 Homebrew）
#   2. 在 ~/.zshenv 里维护一段带标记的配置，让 `ssh host '命令'` 这种非交互方式的环境和终端里一致：
#      PATH 和导出的环境变量（Homebrew 镜像、conda、LANG、各种 *_HOME 等）都取自交互登录 shell 的实际值。
#      在 ~/.zshrc 里改了环境变量之后，重新运行一次本脚本（或虚拟机里的 setup-vm.sh）刷新快照
#   3. 建好后台任务日志目录 ~/.cache/vmjobs
#   4. 可选（--keychain on）：装一个登录后自动启动的 LaunchAgent，让任务用的 tmux 服务运行在桌面登录会话里。
#      这样通过 hostrun 运行的任务能和终端里一样读钥匙串（gh、lark-cli 等的登录状态）。--keychain off 卸载它
set -u

KEYCHAIN=""
while [ $# -gt 0 ]; do
  case "$1" in
    --keychain) KEYCHAIN="${2:-}"; shift 2 ;;
    *) shift ;;
  esac
done

BEGIN_MARK='# >>> claude-vm-hostrun >>>'
END_MARK='# <<< claude-vm-hostrun <<<'
ZSHENV="$HOME/.zshenv"

log() { printf '[setup-host] %s\n' "$*"; }

# ---------- 找 Homebrew ----------
BREW=""
for b in /opt/homebrew/bin/brew /usr/local/bin/brew; do
  [ -x "$b" ] && { BREW="$b"; break; }
done

# ---------- 1. tmux ----------
TMUX_BIN=""
for t in /opt/homebrew/bin/tmux /usr/local/bin/tmux; do
  [ -x "$t" ] && { TMUX_BIN="$t"; break; }
done
if [ -z "$TMUX_BIN" ]; then
  if [ -n "$BREW" ]; then
    log "安装 tmux…"
    HOMEBREW_NO_AUTO_UPDATE=1 "$BREW" install tmux >/dev/null 2>&1 || "$BREW" install tmux
    for t in /opt/homebrew/bin/tmux /usr/local/bin/tmux; do
      [ -x "$t" ] && { TMUX_BIN="$t"; break; }
    done
  else
    log "警告：宿主机没有 Homebrew，跳过 tmux 安装；后台任务（hostrun -d）将不可用。"
  fi
fi
[ -n "$TMUX_BIN" ] && log "tmux：$("$TMUX_BIN" -V)"

# ---------- 2. ~/.zshenv 里的 PATH 和环境变量 ----------
# 在一个干净的环境里启动交互登录 shell，读出它的 PATH 和导出的变量：
# - env -i：不继承当前会话的变量，读到的只来自 rc 文件
# - CLAUDE_VM_HOSTRUN_SKIP=1：让 ~/.zshenv 里本脚本写的那一段不生效，避免把旧快照再读回来
# - perl alarm：rc 文件卡住时 20 秒后放弃
# 值里带换行等控制字符的变量跳过
DUMP=$(env -i HOME="$HOME" USER="$(id -un)" LOGNAME="$(id -un)" SHELL=/bin/zsh TERM=dumb CLAUDE_VM_HOSTRUN_SKIP=1 \
  perl -e 'alarm 20; exec @ARGV' /bin/zsh -lic '
print -r -- "__P__$PATH"
for k in ${(ko)parameters[(R)*export*]}; do
  v=${(P)k}
  [[ ${v//[[:cntrl:]]/} != $v ]] && continue
  print -r -- "__E__$k=${(qq)v}"
done' </dev/null 2>/dev/null)
LOGIN_PATH=$(printf '%s\n' "$DUMP" | sed -n 's/^.*__P__//p' | tail -n 1)
[ -z "$LOGIN_PATH" ] && log "读取登录 shell 的 PATH 失败，改用常见目录"

# 会话自带的、只对当前终端有意义的、以及提示符相关的变量不存
ENV_OUT=""; ENV_NAMES=""
while IFS= read -r line; do
  k=${line%%=*}
  case "$k" in
    ""|*[!A-Za-z0-9_]*) continue ;;
    HOME|USER|LOGNAME|SHELL|TERM|PWD|OLDPWD|SHLVL|_|PATH|FPATH|MANPATH|INFOPATH|CDPATH|TMPDIR) continue ;;
    PS[1-4]|PROMPT*|RPROMPT|RPS[12]|COLUMNS|LINES|CLAUDE_VM_HOSTRUN_SKIP) continue ;;
    CONDA_SHLVL|CONDA_PROMPT_MODIFIER|ZSH|ZSH_*|P9K_*|ITERM_*|TERM_*|SSH_*|XPC_*|__CF*|TMUX|TMUX_PANE|STARSHIP_*) continue ;;
  esac
  ENV_OUT="${ENV_OUT}export $line
"
  ENV_NAMES="${ENV_NAMES:+$ENV_NAMES }$k"
done <<EOF
$(printf '%s\n' "$DUMP" | sed -n 's/^__E__//p')
EOF

# 用户自己装的工具目录；系统目录（/usr/bin 等）和 macOS 自动注入的目录不需要写
is_user_dir() {
  case "$1" in
    ""|/usr/bin|/bin|/usr/sbin|/sbin|/System/*|/var/run/*|/private/*|/pkg/*|/Library/Apple/*) return 1 ;;
  esac
  [ -d "$1" ]
}

ENTRIES=""
add_entry() {
  is_user_dir "$1" || return 0
  case ":$ENTRIES:" in *":$1:"*) return 0 ;; esac
  ENTRIES="${ENTRIES:+$ENTRIES:}$1"
}

if [ -n "$LOGIN_PATH" ]; then
  OLDIFS=$IFS; IFS=:
  for d in $LOGIN_PATH; do add_entry "$d"; done
  IFS=$OLDIFS
fi
# 兜底：常见目录（不存在的会被自动跳过）
for d in "$HOME/.local/bin" /opt/homebrew/bin /opt/homebrew/sbin /usr/local/bin \
         "$HOME/.bun/bin" "$HOME/.cargo/bin" "$HOME/go/bin"; do
  add_entry "$d"
done

BLOCK=$(mktemp)
{
  echo "$BEGIN_MARK"
  echo "# 由 claude-vm-hostrun/scripts/setup-host.sh 生成：PATH 和环境变量的快照，取自交互登录 shell。"
  echo "# 作用是让虚拟机通过 ssh 下发的非交互命令和终端里的环境一致。重新运行 setup-host.sh 会刷新这一段。"
  echo 'if [[ -z ${CLAUDE_VM_HOSTRUN_SKIP-} ]]; then'
  echo "typeset -U path"
  echo "path=("
  OLDIFS=$IFS; IFS=:
  for d in $ENTRIES; do
    case "$d" in
      "$HOME"/*) printf '  "$HOME%s"\n' "${d#$HOME}" ;;
      *)         printf '  "%s"\n' "$d" ;;
    esac
  done
  IFS=$OLDIFS
  echo '  $path'
  echo ")"
  echo "export PATH"
  printf '%s' "$ENV_OUT"
  echo "fi"
  echo "$END_MARK"
} > "$BLOCK"

touch "$ZSHENV"
# 标记必须成对：只有开始标记、没有结束标记时，awk 会把后面的内容全部当成旧段落删掉
NB=$(grep -cxF -- "$BEGIN_MARK" "$ZSHENV"); NE=$(grep -cxF -- "$END_MARK" "$ZSHENV")
if [ "$NB" != "$NE" ] || [ "$NB" -gt 1 ]; then
  log "错误：~/.zshenv 里的 claude-vm-hostrun 标记不成对（开始 $NB 个，结束 $NE 个）。为避免误删配置，没有改动它；请手动修好后重跑。"
  rm -f "$BLOCK"
  exit 1
fi
TMP=$(mktemp)
awk -v b="$BEGIN_MARK" -v e="$END_MARK" -v cf="$BLOCK" '
  $0 == b { while ((getline l < cf) > 0) print l; skip = 1; found = 1; next }
  skip && $0 == e { skip = 0; next }
  !skip { print }
  END {
    if (!found) {
      if (NR > 0) print ""
      while ((getline l < cf) > 0) print l
    }
  }' "$ZSHENV" > "$TMP" && cat "$TMP" > "$ZSHENV"
rm -f "$TMP" "$BLOCK"
log "已更新 ~/.zshenv：PATH $(printf '%s' "$ENTRIES" | tr ':' '\n' | grep -c .) 个目录"
if [ -n "$ENV_NAMES" ]; then
  log "环境变量快照 $(printf '%s\n' $ENV_NAMES | grep -c .) 个：$ENV_NAMES"
else
  log "环境变量快照：没有需要保存的变量"
fi

# ---------- 3. 日志目录 ----------
mkdir -p "$HOME/.cache/vmjobs"

# ---------- 4. 钥匙串：tmux 服务运行在桌面登录会话里 ----------
LABEL=com.claude-vm-hostrun.tmux
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
TCONF="$HOME/.config/claude-vm-hostrun/tmux.conf"
GUI_DOMAIN="gui/$(id -u)"
HOST_KEYCHAIN=0
case "$KEYCHAIN" in
  on)
    if [ -z "$TMUX_BIN" ]; then
      log "警告：没有 tmux，没法启用钥匙串访问"
    elif ! launchctl print "$GUI_DOMAIN" >/dev/null 2>&1; then
      log "警告：宿主机现在没有桌面登录会话（没人登录桌面），没法启用钥匙串访问。登录桌面后重新运行"
    else
      mkdir -p "$(dirname "$TCONF")" "$HOME/Library/LaunchAgents"
      # exit-empty off：没有任务时 tmux 服务也不退出
      printf '%s\n' '# claude-vm-hostrun：任务用的 tmux 服务（tmux -L vmjobs）的配置' 'set -s exit-empty off' > "$TCONF"
      NEW=$(mktemp)
      cat > "$NEW" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<!-- claude-vm-hostrun：登录桌面后启动任务用的 tmux 服务，让 hostrun 的任务能读钥匙串。卸载：setup-vm.sh --keychain off -->
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$TMUX_BIN</string><string>-L</string><string>vmjobs</string>
    <string>-f</string><string>$TCONF</string><string>-D</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
  <key>ProcessType</key><string>Interactive</string>
</dict>
</plist>
EOF
      # 内容没变、服务也在运行时什么都不做，避免打断正在跑的任务
      if cmp -s "$NEW" "$PLIST" && launchctl print "$GUI_DOMAIN/$LABEL" 2>/dev/null | grep -q 'state = running'; then
        rm -f "$NEW"
      else
        mv "$NEW" "$PLIST"
        launchctl bootout "$GUI_DOMAIN/$LABEL" >/dev/null 2>&1 || true
        # 从 SSH 启动的旧 tmux 服务读不到钥匙串；没有任务在跑时换掉它
        if "$TMUX_BIN" -L vmjobs ls >/dev/null 2>&1; then
          log "注意：已有任务在旧的 tmux 服务里运行，等它们结束后重新运行本脚本，钥匙串才会生效"
        fi
        launchctl bootstrap "$GUI_DOMAIN" "$PLIST" >/dev/null 2>&1 || log "警告：launchctl bootstrap 失败"
        sleep 1
      fi
      if launchctl print "$GUI_DOMAIN/$LABEL" 2>/dev/null | grep -q 'state = running'; then
        HOST_KEYCHAIN=1
        log "钥匙串：任务用的 tmux 服务运行在桌面登录会话里（LaunchAgent ${LABEL}）"
      else
        log "警告：LaunchAgent 没有运行起来"
      fi
    fi ;;
  off)
    if [ -f "$PLIST" ]; then
      launchctl bootout "$GUI_DOMAIN/$LABEL" >/dev/null 2>&1 || true
      rm -f "$PLIST" "$TCONF"
      log "钥匙串：已卸载 LaunchAgent $LABEL"
    fi ;;
esac

# ---------- 结果（setup-vm.sh 会解析这几行）----------
CPU=$(sysctl -n machdep.cpu.brand_string)
NCPU=$(sysctl -n hw.ncpu)
MEM_GB=$(( $(sysctl -n hw.memsize) / 1024 / 1024 / 1024 ))
echo "HOST_HOME=$HOME"
echo "HOST_SPEC=${CPU}，$NCPU 核，$MEM_GB GB 内存"
echo "HOST_HAS_TMUX=$([ -n "$TMUX_BIN" ] && echo 1 || echo 0)"
# 不管这次有没有改动，都报告实际状态
launchctl print "$GUI_DOMAIN/$LABEL" 2>/dev/null | grep -q 'state = running' && HOST_KEYCHAIN=1
echo "HOST_KEYCHAIN=$HOST_KEYCHAIN"
