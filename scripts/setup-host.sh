#!/bin/bash
# claude-vm-hostrun：宿主机端配置。在宿主机上执行（setup-vm.sh 会通过 ssh 自动调用；也可以在宿主机上直接 bash setup-host.sh）。
# 做三件事，可重复运行：
#   1. 没有 tmux 就用 Homebrew 装上（没有 Homebrew 则跳过并提示，不会自动装 Homebrew）
#   2. 在 ~/.zshenv 里维护一段带标记的 PATH，让 `ssh host '命令'` 这种非交互方式也能找到 brew/node/python 等
#      PATH 取自宿主机交互登录 shell 的实际 PATH，所以和你平时在终端里用的完全一致
#   3. 建好后台任务日志目录 ~/.cache/vmjobs
set -u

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

# ---------- 2. ~/.zshenv 里的 PATH ----------
# 读取交互登录 shell 的 PATH；用 perl alarm 防止 rc 文件卡住
LOGIN_PATH=$(perl -e 'alarm 20; exec @ARGV' /bin/zsh -lic 'print -r -- "__P__$PATH"' </dev/null 2>/dev/null | sed -n 's/^.*__P__//p' | tail -n 1)
[ -z "$LOGIN_PATH" ] && log "读取登录 shell 的 PATH 失败，改用常见目录"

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
  echo "# 由 claude-vm-hostrun/scripts/setup-host.sh 生成。只设置 PATH，"
  echo "# 让虚拟机通过 ssh 下发的非交互命令也能找到常用工具。重新运行 setup-host.sh 会刷新这一段。"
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
log "已更新 ~/.zshenv 中的 PATH 段（$(printf '%s' "$ENTRIES" | tr ':' '\n' | grep -c .) 个目录）"

# ---------- 3. 日志目录 ----------
mkdir -p "$HOME/.cache/vmjobs"

# ---------- 结果（setup-vm.sh 会解析这几行）----------
CPU=$(sysctl -n machdep.cpu.brand_string)
NCPU=$(sysctl -n hw.ncpu)
MEM_GB=$(( $(sysctl -n hw.memsize) / 1024 / 1024 / 1024 ))
echo "HOST_HOME=$HOME"
echo "HOST_SPEC=$CPU，$NCPU 核，$MEM_GB GB 内存"
echo "HOST_HAS_TMUX=$([ -n "$TMUX_BIN" ] && echo 1 || echo 0)"
