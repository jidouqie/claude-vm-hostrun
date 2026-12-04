#!/bin/bash
# claude-vm-hostrun：端到端自检。在虚拟机里运行。全部 OK 才算配好。
set -u

CONF="${HOSTRUN_CONF:-$HOME/.config/claude-vm-hostrun/env}"
[ -f "$CONF" ] || { echo "FAIL 找不到 ${CONF}，请先运行 setup-vm.sh"; exit 1; }
SHARE_MAPS=()
# shellcheck disable=SC1090
. "$CONF"
PATH="$HOME/.local/bin:$PATH"
SHARE_ROOT=${SHARE_ROOT-}

fails=0
pass() { printf '   OK   %s\n' "$*"; }
fail() { printf '   FAIL %s\n' "$*"; fails=$((fails + 1)); }

# 用来做测试的共享根目录：共享了主目录就用它，否则用第一个额外的共享目录
if [ -n "$SHARE_ROOT" ]; then TEST_VM=$SHARE_ROOT
elif [ ${#SHARE_MAPS[@]} -gt 0 ]; then TEST_VM=${SHARE_MAPS[0]%%=/*}
else echo "FAIL 配置里没有任何共享目录，请重新运行 setup-vm.sh"; exit 1
fi
D=".hostrun-check-$$"          # 测试用的临时目录，结束时删除
JOB="verify-$$"

# 1. 免密登录
if ssh -n -o BatchMode=yes -o ConnectTimeout=5 "$HOST_ALIAS" true 2>/dev/null; then
  pass "免密登录 ssh $HOST_ALIAS"
else
  fail "免密登录 ssh $HOST_ALIAS"; echo "   后续检查依赖 SSH，停止。"; exit 1
fi

# 2. 命令确实跑在物理机上
CPU=$(ssh -n "$HOST_ALIAS" 'sysctl -n machdep.cpu.brand_string' 2>/dev/null)
case "$CPU" in
  *Virtual*|"") fail "宿主机 CPU 看起来是虚拟的：${CPU:-取不到}" ;;
  *) pass "命令在物理 CPU 上执行：$CPU" ;;
esac

# 3. 非交互 PATH
if ssh -n "$HOST_ALIAS" 'command -v tmux >/dev/null' 2>/dev/null; then
  pass "宿主机非交互 PATH 能找到 tmux"
else
  fail "宿主机非交互 PATH 找不到 tmux（任务接回和后台任务都需要它）"
fi

# 4. hostrun 与路径换算
if command -v hostrun >/dev/null; then
  pass "hostrun 已安装：$(command -v hostrun)"
else
  fail "hostrun 不在 PATH 里"; echo "   后续检查依赖 hostrun，停止。"; exit 1
fi
TEST_HOST=$(hostrun --path "$TEST_VM" 2>/dev/null)
HP=$(hostrun --path "$TEST_VM/a b/c" 2>/dev/null)
if [ -n "$TEST_HOST" ] && [ "$HP" = "$TEST_HOST/a b/c" ]; then
  pass "路径换算：$TEST_VM → $TEST_HOST"
else
  fail "路径换算结果不对：${HP:-空}"
fi

# 5. 前台执行：工作目录、退出码、参数转义、标准输入
cd "$TEST_VM" || { fail "进不了 $TEST_VM"; exit 1; }
OUT=$(hostrun 'pwd' 2>&1)
[ "$OUT" = "$TEST_HOST" ] && pass "前台执行，工作目录正确：$OUT" || fail "前台执行的工作目录不对：$OUT"
hostrun 'exit 7' >/dev/null 2>&1
[ $? -eq 7 ] && pass "退出码原样返回" || fail "退出码没有原样返回"
OUT=$(hostrun 'echo out; echo err >&2' 2>/dev/null)
[ "$OUT" = "out" ] && pass "标准输出和错误输出分开返回" || fail "标准输出里混进了别的内容：$OUT"
OUT=$(hostrun printf '%s|' 'a b' '==' '$HOME' "it's" 2>&1)
[ "$OUT" = "a b|==|\$HOME|it's|" ] && pass "多个参数原样传到宿主机（空格、==、\$、引号）" || fail "参数转义不对：$OUT"
OUT=$(printf 'x\ny\nz\n' | hostrun 'wc -l' 2>&1 | tr -d ' ')
[ "$OUT" = "3" ] && pass "标准输入能转发给前台命令" || fail "标准输入没有转发：$OUT"
OUT=$(printf '1\n2\n3\n' | while read -r x; do hostrun --ls >/dev/null 2>&1; hostrun -n true; printf '%s' "$x"; done)
[ "$OUT" = "123" ] && pass "管理命令和 -n 不会吞掉循环里的标准输入" || fail "循环里的标准输入被吞掉了：$OUT"

# 5b. 转发命令：路径参数换算成宿主机路径；当前目录不在共享目录里时退回宿主机主目录
OUT=$(cd / && hostrun --exec printf '%s|' "$TEST_VM/a b" "--out=$TEST_VM/x" 'echo hi; echo no' 2>&1)
[ "$OUT" = "$TEST_HOST/a b|--out=$TEST_HOST/x|echo hi; echo no|" ] && pass "转发命令：路径参数自动换算，参数原样传递" || fail "转发命令的参数不对：$OUT"
OUT=$(cd / && hostrun -H pwd 2>&1)
[ "$OUT" = "$HOST_HOME" ] && pass "-H：当前目录不在共享目录里时，在宿主机主目录执行" || fail "-H 的工作目录不对：$OUT"
(cd / && hostrun pwd) >/dev/null 2>&1
[ $? -eq 1 ] && pass "不加 -H 时，在没共享的目录里拒绝执行" || fail "在没共享的目录里没有拒绝执行"
OUT=$(cd / && hostrun --exec pwd 2>&1)
[ "$OUT" = "$HOST_HOME" ] && pass "转发命令：不在共享目录里时在宿主机主目录执行" || fail "转发命令的工作目录不对：$OUT"

# 6. 虚拟机新建的文件，宿主机能写（用新开的 zsh，验证 ~/.zshenv 里的 umask 生效）
zsh -c "mkdir -p '$TEST_VM/$D' && echo vm > '$TEST_VM/$D/f'"
if ssh -n "$HOST_ALIAS" "echo host >> '$TEST_HOST/$D/f' && touch '$TEST_HOST/$D/g'" 2>/dev/null; then
  pass "虚拟机新建的文件和文件夹，宿主机能写入（umask 002 生效）"
else
  fail "宿主机写不了虚拟机新建的文件：检查虚拟机 ~/.zshenv 里的 umask 002"
fi

# 7. 后台任务 + 产物出现在共享目录
if (cd "$TEST_VM/$D" && hostrun -d "$JOB" "sleep 1; sysctl -n hw.ncpu > ncpu.txt; exit 5") >/dev/null 2>&1; then
  hostrun --wait "$JOB" -T 1 >/dev/null 2>&1; RC_T=$?
  hostrun --wait "$JOB" >/dev/null 2>&1; RC=$?
  if [ $RC -eq 5 ] && [ -s "$TEST_VM/$D/ncpu.txt" ]; then
    pass "后台任务完成，退出码正确，产物在虚拟机共享目录可见（宿主机 $(cat "$TEST_VM/$D/ncpu.txt") 核）"
  else
    fail "后台任务结果不对：退出码 ${RC}，产物 $([ -s "$TEST_VM/$D/ncpu.txt" ] && echo 有 || echo 没有)"
  fi
  [ $RC_T -eq 124 ] || [ $RC_T -eq 5 ] || fail "--wait -T 的超时返回值不对：$RC_T"
else
  fail "后台任务启动失败（hostrun -d）"
fi

# 8. 前台命令被中断后，任务继续运行，并且能接回输出和退出码
FG="fg-verify-$$"
HOSTRUN_FG_NAME="$FG" hostrun 'echo begin; sleep 4; echo end; exit 3' >/dev/null 2>&1 &
HPID=$!
sleep 2; kill "$HPID" 2>/dev/null; wait "$HPID" 2>/dev/null
OUT=$(hostrun --attach "$FG" 2>/dev/null); RC=$?
if [ $RC -eq 3 ] && [ "$OUT" = "begin
end" ]; then
  pass "前台命令被中断后任务继续运行，--attach 能接回完整输出和退出码"
else
  fail "中断后接回失败：退出码 ${RC}，输出 $(printf '%s' "$OUT" | tr '\n' '|')"
fi

# 9. 钥匙串（启用了 --keychain on 才检查）
if [ "${KEYCHAIN:-off}" = on ]; then
  if hostrun -n 'security show-keychain-info "$HOME/Library/Keychains/login.keychain-db"' >/dev/null 2>&1; then
    pass "hostrun 的任务能读宿主机钥匙串"
  else
    fail "hostrun 的任务读不到钥匙串：宿主机可能没有登录桌面，或 LaunchAgent 没运行（重新运行 setup-vm.sh 看提示）"
  fi
fi

# 10. 清单里的 skill 和转发命令都接上了，链接进来的 skill 都读得到
if SYNC_OUT=$(hostrun --sync 2>&1); then
  pass "清单已同步：$(printf '%s\n' "$SYNC_OUT" | tail -n 1)"
else
  fail "清单里有没接上的项：$(printf '%s\n' "$SYNC_OUT" | tail -n 3 | tr '\n' ' ')"
fi
BROKEN=""
for l in "$HOME"/.claude/skills/*; do
  [ -L "$l" ] || continue
  [ -r "$l/SKILL.md" ] || BROKEN="$BROKEN $(basename "$l")"
done
if [ -z "$BROKEN" ]; then
  pass "链接进来的 skill 都读得到"
else
  fail "这些 skill 的链接读不到（共享目录缓存过期的话运行 hostrun --heal）：$BROKEN"
fi

# 清理测试留下的东西（目录名和任务名都带本进程号，不会碰到别的文件）
cd / || true
[ -n "$TEST_VM" ] && [ -d "$TEST_VM/$D" ] && rm -rf "${TEST_VM:?}/${D:?}"
ssh -n "$HOST_ALIAS" "cd ~/.cache/vmjobs 2>/dev/null && rm -f $JOB.sh $JOB.log $JOB.exit $JOB.meta $FG.sh $FG.out $FG.err $FG.exit $FG.meta $FG.in" 2>/dev/null

echo
if [ $fails -eq 0 ]; then echo "自检通过。"; else echo "自检有 $fails 项失败。"; exit 1; fi
