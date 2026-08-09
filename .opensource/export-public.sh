#!/usr/bin/env bash
# 从当前私有工作区按白名单导出可公开快照，不复制 Git 历史或生产部署文件。
set -euo pipefail
cd "$(dirname "$0")/.."

DEST="${1:-}"
[[ -n "$DEST" ]] || { echo "用法: bash .opensource/export-public.sh <目标目录>" >&2; exit 1; }

ROOT=$(pwd -P)
DEST_PARENT=$(dirname "$DEST")
DEST_NAME=$(basename "$DEST")
mkdir -p "$DEST_PARENT"
DEST_PARENT=$(cd "$DEST_PARENT" && pwd -P)
DEST_ABS="${DEST_PARENT}/${DEST_NAME}"

[[ "$DEST_ABS" != "$ROOT" ]] || { echo "✗ 目标目录不能是当前仓库" >&2; exit 1; }
if [[ -d "$DEST_ABS" && -n "$(find "$DEST_ABS" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
  echo "✗ 目标目录非空，未覆盖任何文件：$DEST_ABS" >&2
  exit 1
fi
[[ ! -e "$DEST_ABS" || -d "$DEST_ABS" ]] || { echo "✗ 目标路径不是目录：$DEST_ABS" >&2; exit 1; }

while IFS= read -r path; do
  [[ -n "$path" ]] || continue
  [[ -e "$path" ]] || { echo "✗ 白名单文件不存在：$path" >&2; exit 1; }
done < .opensource/public-files.txt

mkdir -p "$DEST_ABS"
tar -cf - -T .opensource/public-files.txt | tar -xf - -C "$DEST_ABS"

echo "✓ 公共快照已导出：$DEST_ABS"
echo "  未包含 .git、生产部署 workflow、内部技能、.env、业务凭据和迁移数据。"
