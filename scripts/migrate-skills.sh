#!/bin/bash
# claude-vm-hostrun：把这台虚拟机里的 skill 搬到宿主机的 skill 库（~/.agents/skills），虚拟机里换成链接。
# 在虚拟机里运行。默认只预览要做什么；加 --apply 才真正执行。
#
#   bash scripts/migrate-skills.sh            预览
#   bash scripts/migrate-skills.sh --apply    执行
#
# 每个 skill 的处理方式：
#   - 宿主机库里没有：搬过去
#   - 两边都有、内容一样：只把虚拟机里的换成链接
#   - 两边都有、内容不同：SKILL.md 较新的一边为准（虚拟机较新就更新宿主机库，宿主机较新就保留宿主机的）
# 不处理：已经是链接的、按本机生成的（claude-vm-hostrun）、应用自己管理的（synced）、没有 SKILL.md 的目录。
#
# 保险措施：执行前把宿主机的整个 skill 库打包备份；虚拟机里原来的目录移到废纸篓，不直接删除；
# 每个 skill 搬过去后先逐个文件核对一致，再动虚拟机里的那份。
set -u

APPLY=0
[ "${1:-}" = "--apply" ] && APPLY=1

CONF="${HOSTRUN_CONF:-$HOME/.config/claude-vm-hostrun/env}"
[ -f "$CONF" ] || { echo "找不到 ${CONF}，请先运行 setup-vm.sh"; exit 1; }
# shellcheck disable=SC1090
. "$CONF"
PATH="$HOME/.local/bin:$PATH"
[ -n "${SHARE_ROOT:-}" ] || { echo "这个脚本需要宿主机主目录共享进虚拟机（要通过共享目录核对文件）"; exit 1; }

SK="$HOME/.claude/skills"
STORE_VM="$SHARE_ROOT/.agents/skills"       # 宿主机 skill 库在虚拟机里的路径
TS=$(date +%Y%m%d-%H%M%S)
TRASH="$HOME/.Trash/claude-skills-migrated-$TS"

ssh -n -o BatchMode=yes "$HOST_ALIAS" 'mkdir -p ~/.agents/skills' || { echo "连不上宿主机"; exit 1; }
[ -d "$STORE_VM" ] || { echo "虚拟机里看不到 ${STORE_VM}（共享目录缓存过期的话运行 hostrun --refresh \"$SHARE_ROOT/.agents\"）"; exit 1; }

same_content() { diff -rq -x .DS_Store "$1" "$2" >/dev/null 2>&1; }

n_move=0; n_link=0; n_update=0; n_keep=0; n_skip=0; n_fail=0
PLAN=""
for d in "$SK"/*; do
  n=$(basename "$d")
  if [ -L "$d" ]; then n_skip=$((n_skip + 1)); continue; fi
  [ -d "$d" ] || continue
  case "$n" in claude-vm-hostrun|synced) n_skip=$((n_skip + 1)); continue ;; esac
  [ -f "$d/SKILL.md" ] || { n_skip=$((n_skip + 1)); continue; }
  if [ ! -e "$STORE_VM/$n" ]; then act="move"
  elif same_content "$d" "$STORE_VM/$n"; then act="link"
  elif [ "$d/SKILL.md" -nt "$STORE_VM/$n/SKILL.md" ]; then act="update"
  else act="keep"
  fi
  PLAN="${PLAN}$act $n
"
done

label() {
  case "$1" in
    move)   echo "搬到宿主机" ;;
    link)   echo "两边一样，只换成链接" ;;
    update) echo "虚拟机的较新，更新宿主机库" ;;
    keep)   echo "宿主机的较新，保留宿主机的" ;;
  esac
}

echo "计划（虚拟机 $SK → 宿主机 ~/.agents/skills）："
for a in move update keep link; do
  names=$(printf '%s' "$PLAN" | awk -v a="$a" '$1==a{print $2}' | tr '\n' ' ')
  c=$(printf '%s' "$PLAN" | awk -v a="$a" '$1==a' | grep -c .)
  [ "$c" -gt 0 ] && printf '  %s（%s 个）：%s\n' "$(label "$a")" "$c" "$names"
done
echo "  跳过（链接、本机专属、应用管理的）：$n_skip 个"

if [ $APPLY -eq 0 ]; then
  echo
  echo "这是预览，什么都没有改。确认后运行：bash $0 --apply"
  exit 0
fi

echo
echo "== 备份宿主机的 skill 库"
# shellcheck disable=SC2029
ssh -n "$HOST_ALIAS" "cd ~/.agents && tar czf skills-backup-$TS.tgz skills && ls -lh skills-backup-$TS.tgz | awk '{print \"   ~/.agents/\" \$NF \"  \" \$5}'" || { echo "备份失败，停止"; exit 1; }
mkdir -p "$TRASH"

echo "== 逐个处理"
while IFS=' ' read -r act n; do
  [ -n "$n" ] || continue
  src="$SK/$n"
  case "$act" in
    move|update)
      if [ "$act" = update ]; then
        # 宿主机上的旧版本挪到一边（备份包里也有一份）
        # shellcheck disable=SC2029
        ssh -n "$HOST_ALIAS" "mkdir -p ~/.agents/skills-replaced-$TS && mv ~/.agents/skills/'$n' ~/.agents/skills-replaced-$TS/" || { echo "   ✗ ${n}：挪开宿主机旧版本失败"; n_fail=$((n_fail + 1)); continue; }
      fi
      # 用 tar 通过 ssh 传过去：文件在宿主机上归宿主机用户所有
      # shellcheck disable=SC2029
      if ! COPYFILE_DISABLE=1 tar -C "$SK" --exclude .DS_Store -cf - "$n" | ssh "$HOST_ALIAS" "tar -C ~/.agents/skills -xf -"; then
        echo "   ✗ ${n}：传输失败"; n_fail=$((n_fail + 1)); continue
      fi
      # 通过共享目录核对；看不到的话可能是共享目录缓存过期，刷新一次
      [ -d "$STORE_VM/$n" ] || hostrun --refresh "$STORE_VM/$n" >/dev/null 2>&1
      if ! same_content "$src" "$STORE_VM/$n"; then
        echo "   ✗ ${n}：传过去的内容核对不一致，虚拟机里的没有动"; n_fail=$((n_fail + 1)); continue
      fi
      [ "$act" = move ] && n_move=$((n_move + 1)) || n_update=$((n_update + 1)) ;;
    link) n_link=$((n_link + 1)) ;;
    keep) n_keep=$((n_keep + 1)) ;;
  esac
  mv "$src" "$TRASH/" || { echo "   ✗ ${n}：移到废纸篓失败"; n_fail=$((n_fail + 1)); continue; }
  if hostrun --link-skill "$n" >/dev/null; then
    echo "   ✓ ${n}（$(label "$act")）"
  else
    # 链接失败就把原来的目录放回去
    mv "$TRASH/$n" "$src"
    echo "   ✗ ${n}：链接失败，已恢复原样"; n_fail=$((n_fail + 1))
  fi
done <<EOF
$PLAN
EOF

echo "== 修复宿主机 ~/.claude/skills 里的坏链接（指向 skill 库、但路径写错的）"
ssh -n "$HOST_ALIAS" 'cd ~/.claude/skills 2>/dev/null || exit 0
fixed=0
for l in *; do
  [ -L "$l" ] || continue
  [ -e "$l" ] && continue
  if [ -f "$HOME/.agents/skills/$l/SKILL.md" ]; then
    ln -sfn "../../.agents/skills/$l" "$l" && fixed=$((fixed + 1))
  fi
done
echo "   修好 $fixed 个"'

echo
echo "完成：搬过去 ${n_move} 个，更新宿主机 ${n_update} 个，保留宿主机 ${n_keep} 个，只换链接 ${n_link} 个，失败 ${n_fail} 个。"
echo "虚拟机里原来的目录在废纸篓：$TRASH"
echo "宿主机库的备份：~/.agents/skills-backup-$TS.tgz"
[ $n_fail -eq 0 ]
