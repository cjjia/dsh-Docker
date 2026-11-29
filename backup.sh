#!/bin/bash
# 升级前快照：把 dsh 的持久目录打成一个 tar.gz，出问题时一条命令回滚。
#
#   ./backup.sh                 # 备份到 ./backups/dsh-YYYYmmdd-HHMMSS.tar.gz
#   ./backup.sh /mnt/nas/dsh    # 备份到指定目录
#   DSH_BACKUP_KEEP=10 ./backup.sh   # 保留最近 10 份（默认 5）
#
# 建议在 docker compose stop 之后再跑，避免打包到写了一半的会话文件；
# 不停容器也能备份，只是不保证单文件的一致性。
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEST="${1:-$SRC/backups}"
KEEP="${DSH_BACKUP_KEEP:-5}"
TS="$(date +%Y%m%d-%H%M%S)"
ARCHIVE="$DEST/dsh-$TS.tar.gz"

# 只打包真实存在且非空的目录，缺哪个就跳过，不让备份整体失败。
ITEMS=()
for d in data home workspace; do
  if [ -d "$SRC/$d" ]; then
    ITEMS+=("$d")
  fi
done
if [ "${#ITEMS[@]}" -eq 0 ]; then
  echo "错误：$SRC 下没有 data / home / workspace，这不是 dsh 的部署目录？" >&2
  exit 1
fi

mkdir -p "$DEST"

echo "备份源：$SRC"
echo "包含：  ${ITEMS[*]}"
command -v docker >/dev/null 2>&1 && docker ps --filter name=dsh --format '运行中容器：{{.Names}} ({{.Image}})' 2>/dev/null || true

# 先写临时文件再改名，中途失败不会留下半个归档冒充备份。
tar -czf "$ARCHIVE.part" -C "$SRC" "${ITEMS[@]}"
mv "$ARCHIVE.part" "$ARCHIVE"

# 校验归档可读，并数一下条目数 —— 0 条基本说明打错了。
ENTRIES=$(tar -tzf "$ARCHIVE" 2>/dev/null | wc -l | tr -d ' ')
if [ "$ENTRIES" -lt 1 ]; then
  echo "错误：归档为空，备份失败：$ARCHIVE" >&2
  exit 1
fi

SIZE=$(du -h "$ARCHIVE" | cut -f1)
echo "完成：$ARCHIVE（$SIZE，$ENTRIES 个条目）"

# 只保留最近 $KEEP 份，配合 cron 定时跑不会堆满磁盘。
if [ "$KEEP" -gt 0 ]; then
  OLD=$(ls -1t "$DEST"/dsh-*.tar.gz 2>/dev/null | tail -n +$((KEEP + 1)) || true)
  if [ -n "$OLD" ]; then
    echo "清理旧备份："
    echo "$OLD" | while read -r f; do echo "  - $(basename "$f")"; rm -f "$f"; done
  fi
fi

echo
echo "回滚方法："
echo "  docker compose down"
echo "  rm -rf data home workspace"
echo "  tar -xzf $ARCHIVE -C $SRC"
echo "  docker compose up -d"
