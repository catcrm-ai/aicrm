#!/usr/bin/env bash
set -euo pipefail

# 生成可发布至 WorkBuddy 开放平台的招财猫CRM连接器 zip 包
# 默认将 catcrm/ 内的文件打在 zip 根目录；传入 --with-root-dir 可保留 catcrm/ 顶层目录

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOURCE_DIR="$SCRIPT_DIR/catcrm"
OUTPUT_ZIP="$SCRIPT_DIR/catcrm-connector.zip"
WITH_ROOT_DIR=false

if [[ "${1:-}" == "--with-root-dir" ]]; then
  WITH_ROOT_DIR=true
fi

if [[ ! -d "$SOURCE_DIR" ]]; then
  echo "错误：未找到连接器源目录 $SOURCE_DIR" >&2
  exit 1
fi

rm -f "$OUTPUT_ZIP"

if [[ "$WITH_ROOT_DIR" == "true" ]]; then
  (
    cd "$SCRIPT_DIR"
    zip -r -X "$OUTPUT_ZIP" catcrm \
      -x "*.DS_Store" -x "*/.DS_Store" -x "__MACOSX/*" -x "*/__MACOSX/*"
  )
else
  (
    cd "$SOURCE_DIR"
    zip -r -X "$OUTPUT_ZIP" . \
      -x "*.DS_Store" -x "*/.DS_Store" -x "__MACOSX/*" -x "*/__MACOSX/*"
  )
fi

echo "已生成连接器压缩包：$OUTPUT_ZIP"
unzip -l "$OUTPUT_ZIP"
