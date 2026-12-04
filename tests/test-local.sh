#!/bin/bash
# 不依赖宿主机连接的本地测试：语法、路径换算、参数转义、配置段改写、shellcheck。
# 在虚拟机或宿主机上都能跑：bash tests/test-local.sh
# 需要连宿主机的端到端检查在 scripts/verify.sh 里。
set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
HOSTRUN="$REPO/scripts/hostrun"
T=$(mktemp -d) || exit 1
T=$(cd "$T" && pwd -P)
cleanup() { [ -n "$T" ] && [ -d "$T" ] && rm -rf "${T:?}"; }
trap cleanup EXIT

fails=0
pass() { printf '   OK   %s\n' "$*"; }
fail() { printf '   FAIL %s\n' "$*"; fails=$((fails + 1)); }
# expect 说明 期望值 实际值
expect() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1：期望 [$2]，实际 [$3]"; fi; }

echo "== 语法（macOS 自带的 /bin/bash 3.2）"
BASH_BIN=/bin/bash; [ -x "$BASH_BIN" ] || BASH_BIN=bash
for f in "$REPO"/scripts/hostrun "$REPO"/scripts/*.sh "$REPO"/tests/*.sh; do
  if "$BASH_BIN" -n "$f" 2>/dev/null; then pass "$(basename "$f")"; else fail "语法错误：$f"; fi
done

echo "== 变量名后面紧跟非 ASCII 字符（UTF-8 下 bash 3.2 和 zsh 会解析错，要写成 \${变量}）"
BAD=$(grep -nE '\$[A-Za-z_][A-Za-z0-9_]*[^ -~[:space:]]' "$REPO"/scripts/hostrun "$REPO"/scripts/*.sh "$REPO"/tests/*.sh 2>/dev/null | grep -v '^[^:]*:[0-9]*:[[:space:]]*#' | head -5)
if [ -z "$BAD" ]; then pass "没有这种写法"; else fail "发现这种写法：$BAD"; fi

echo "== 路径换算"
mkdir -p "$T/share/Home/code/proj" "$T/share/Home/a b" "$T/share/extra/x" "$T/other"
ln -s "$T/share/Home/code" "$T/link"
cat > "$T/env" <<EOF
HOST_ALIAS=nohost
HOST_HOME=/Users/hostuser
SHARE_ROOT='$T/share/Home'
SHARE_MAPS=( '$T/share/extra=/Volumes/Data/extra' )
EOF
hr() { HOSTRUN_CONF="$T/env" "$BASH_BIN" "$HOSTRUN" "$@"; }
expect "共享根目录"            "/Users/hostuser"            "$(hr --path "$T/share/Home" 2>&1)"
expect "带空格的子路径"        "/Users/hostuser/a b/c"      "$(hr --path "$T/share/Home/a b/c" 2>&1)"
expect "末尾的斜杠"            "/Users/hostuser/code"       "$(hr --path "$T/share/Home/code/" 2>&1)"
expect "额外的共享目录"        "/Volumes/Data/extra/x/y"    "$(hr --path "$T/share/extra/x/y" 2>&1)"
expect "经过符号链接"          "/Users/hostuser/code/proj"  "$(hr --path "$T/link/proj" 2>&1)"
expect "符号链接下还不存在的文件" "/Users/hostuser/code/new.txt" "$(hr --path "$T/link/new.txt" 2>&1)"
expect "相对路径"              "/Users/hostuser/code/proj"  "$(cd "$T/share/Home/code" && hr --path proj 2>&1)"
expect "已经是宿主机路径"      "/Users/hostuser/x"          "$(hr --path /Users/hostuser/x 2>&1)"
expect "额外目录的宿主机路径"  "/Volumes/Data/extra/y"      "$(hr --path /Volumes/Data/extra/y 2>&1)"
hr --path "$T/other" >/dev/null 2>&1; expect "没共享的路径要报错" "1" "$?"
(cd "$T/other" && hr true) >/dev/null 2>&1; expect "在没共享的目录里执行要报错" "1" "$?"

# 没有共享整个主目录、只共享了部分目录
cat > "$T/env2" <<EOF
HOST_ALIAS=nohost
HOST_HOME=/Users/hostuser
SHARE_ROOT=''
SHARE_MAPS=( '$T/share/Home/code=/Users/hostuser/code' '$T/share/extra=/Volumes/Data/extra' )
EOF
hr2() { HOSTRUN_CONF="$T/env2" "$BASH_BIN" "$HOSTRUN" "$@"; }
expect "只共享部分目录：共享的"   "/Users/hostuser/code/proj" "$(hr2 --path "$T/share/Home/code/proj" 2>&1)"
expect "只共享部分目录：第二个"   "/Volumes/Data/extra/x"     "$(hr2 --path "$T/share/extra/x" 2>&1)"
hr2 --path "$T/share/Home/a b" >/dev/null 2>&1; expect "只共享部分目录：没共享的要报错" "1" "$?"

echo "== 参数检查"
expect "-d 缺参数"   "hostrun: -d 后面缺少任务名"  "$(hr -d 2>&1)"
expect "-C 缺参数"   "hostrun: -C 后面缺少目录"    "$(hr -C 2>&1)"
expect "任务名非法"  "1"  "$(hr --kill 'a b' >/dev/null 2>&1; echo $?)"
expect "未知选项"    "1"  "$(hr --nope >/dev/null 2>&1; echo $?)"

echo "== 参数转义"
eval "$(sed -n '/^q() {/p' "$HOSTRUN")"
for s in 'a b' "it's" '==' '=ls' '$HOME' '' '~' '中文 *' 'a"b' "'" '\'; do
  eval "set -- $(q "$s")"
  expect "转义后还原 [$s]" "$s" "${1-}"
done

echo "== 配置段改写（replace_block）"
die() { shift; echo "DIE: $*"; exit 1; }   # 和 setup-vm.sh 里一样会退出，所以下面「标记不成对」那一项放在子 shell 里跑
eval "$(sed -n '/^replace_block() {/,/^}/p' "$REPO/scripts/setup-vm.sh")"
BEG='# >>> claude-vm-hostrun >>>'; END='# <<< claude-vm-hostrun <<<'
printf '%s\nnew\n%s\n' "$BEG" "$END" > "$T/block"
F="$T/rb1"; : > "$F"; replace_block "$F" "$BEG" "$END" "$T/block"
expect "空文件：追加" "$BEG|new|$END|" "$(tr '\n' '|' < "$F")"
F="$T/rb2"; printf 'before\n%s\nold\n%s\nafter\n' "$BEG" "$END" > "$F"; replace_block "$F" "$BEG" "$END" "$T/block"
expect "已有段落：原地替换，前后内容保留" "before|$BEG|new|$END|after|" "$(tr '\n' '|' < "$F")"
SUM=$(cksum < "$F"); replace_block "$F" "$BEG" "$END" "$T/block"
expect "重复运行内容不变" "$SUM" "$(cksum < "$F")"
F="$T/rb3"; printf 'before\n' > "$F"; replace_block "$F" "$BEG" "$END" "$T/block"
expect "没有段落：追加到末尾" "before||$BEG|new|$END|" "$(tr '\n' '|' < "$F")"
F="$T/rb4"; printf 'before\n%s\nold\nUSER LINE\n' "$BEG" > "$F"; SUM=$(cksum < "$F")
( replace_block "$F" "$BEG" "$END" "$T/block" ) >/dev/null 2>&1
expect "标记不成对：报错退出" "1" "$?"
expect "标记不成对：不改文件" "$SUM" "$(cksum < "$F")"

echo "== shellcheck"
if command -v shellcheck >/dev/null 2>&1; then
  if shellcheck -S warning "$REPO"/scripts/hostrun "$REPO"/scripts/*.sh "$REPO"/tests/*.sh; then
    pass "shellcheck 没有警告"
  else
    fail "shellcheck 有警告"
  fi
else
  echo "   跳过：没有安装 shellcheck（brew install shellcheck）"
fi

echo
if [ $fails -eq 0 ]; then echo "本地测试通过。"; else echo "本地测试有 $fails 项失败。"; exit 1; fi
