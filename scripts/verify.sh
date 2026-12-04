#!/bin/bash
# claude-vm-hostrun：端到端自检。在虚拟机里运行。全部 OK 才算配好。
set -u

CONF="$HOME/.config/claude-vm-hostrun/env"
[ -f "$CONF" ] || { echo "FAIL 找不到 $CONF，请先运行 setup-vm.sh"; exit 1; }
. "$CONF"
PATH="$HOME/.local/bin:$PATH"

fails=0
pass() { printf '   OK   %s\n' "$*"; }
fail() { printf '   FAIL %s\n' "$*"; fails=$((fails + 1)); }

# 1. 免密登录
if ssh -o BatchMode=yes -o ConnectTimeout=5 "$HOST_ALIAS" true 2>/dev/null; then
  pass "免密登录 ssh $HOST_ALIAS"
else
  fail "免密登录 ssh $HOST_ALIAS"; echo "   后续检查依赖 SSH，停止。"; exit 1
fi

# 2. 命令确实跑在物理机上
CPU=$(ssh "$HOST_ALIAS" 'sysctl -n machdep.cpu.brand_string' 2>/dev/null)
case "$CPU" in
  *Virtual*|"") fail "宿主机 CPU 看起来是虚拟的：${CPU:-取不到}" ;;
  *) pass "命令在物理 CPU 上执行：$CPU" ;;
esac

# 3. 非交互 PATH
MISSING=$(ssh "$HOST_ALIAS" 'for t in brew tmux; do command -v $t >/dev/null || printf "%s " $t; done' 2>/dev/null)
[ -z "$MISSING" ] && pass "宿主机非交互 PATH 能找到 brew、tmux" || fail "宿主机非交互 PATH 找不到：$MISSING"

# 4. hostrun 与路径换算
if command -v hostrun >/dev/null; then
  pass "hostrun 已安装：$(command -v hostrun)"
else
  fail "hostrun 不在 PATH 里"
fi
HP=$(hostrun --path "$SHARE_ROOT/code" 2>/dev/null)
[ "$HP" = "$HOST_HOME/code" ] && pass "路径换算：$SHARE_ROOT/code → $HP" || fail "路径换算结果不对：${HP:-空}"

# 5. 前台执行：工作目录换算、退出码透传
OUT=$(cd "$SHARE_ROOT" && hostrun 'pwd' 2>&1)
[ "$OUT" = "$HOST_HOME" ] && pass "前台执行，工作目录正确：$OUT" || fail "前台执行的工作目录不对：$OUT"
(cd "$SHARE_ROOT" && hostrun 'exit 7') >/dev/null 2>&1
[ $? -eq 7 ] && pass "退出码原样返回" || fail "退出码没有原样返回"

# 5b. 虚拟机新建的文件，宿主机能写（用新开的 zsh，验证 ~/.zshenv 里的 umask 生效）
PT=".cache/vmjobs/permcheck-$$"
zsh -c "mkdir -p '$SHARE_ROOT/$PT' && echo vm > '$SHARE_ROOT/$PT/f'"
if ssh "$HOST_ALIAS" "echo host >> ~/$PT/f && touch ~/$PT/g" 2>/dev/null; then
  pass "虚拟机新建的文件和文件夹，宿主机能写入（umask 002 生效）"
else
  fail "宿主机写不了虚拟机新建的文件：检查虚拟机 ~/.zshenv 里的 umask 002"
fi
rm -rf "${SHARE_ROOT:?}/$PT"

# 6. 后台任务 + 产物出现在共享目录
N="verify-$$"
OUTFILE=".cache/vmjobs/$N.out"
if (cd "$SHARE_ROOT" && hostrun -d "$N" "sleep 1; sysctl -n hw.ncpu > $OUTFILE") >/dev/null 2>&1 \
   && hostrun --wait "$N" >/dev/null 2>&1; then
  if [ -s "$SHARE_ROOT/$OUTFILE" ]; then
    pass "后台任务（tmux）完成，产物在虚拟机共享目录可见（宿主机 $(cat "$SHARE_ROOT/$OUTFILE") 核）"
  else
    fail "后台任务跑完了，但虚拟机里看不到产物 $SHARE_ROOT/$OUTFILE"
  fi
else
  fail "后台任务失败（hostrun -d / wait）"
fi
ssh "$HOST_ALIAS" "rm -f ~/.cache/vmjobs/$N.out ~/.cache/vmjobs/$N.log ~/.cache/vmjobs/$N.sh" 2>/dev/null

echo
if [ $fails -eq 0 ]; then echo "自检通过。"; else echo "自检有 $fails 项失败。"; exit 1; fi
