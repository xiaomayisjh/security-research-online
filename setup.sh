#!/usr/bin/env bash
# 沙箱环境初始化入口（转调 bust.sh 的 --setup）
#
#   curl -fsSL https://raw.githubusercontent.com/xiaomayisjh/security-research-online/main/setup.sh \
#     | bash -s -- --setup --llm-key "sk-xxx"
#
# 参数原样透传：--setup / --llm-key / --profile / --keepalive / --keepalive-interval ...
set -euo pipefail

RAW=${RAW_BASE:-https://raw.githubusercontent.com/xiaomayisjh/security-research-online/main}
TMP=$(mktemp /tmp/.oh-setup-XXXXXX.sh)
trap 'rm -f "$TMP"' EXIT

curl -fsSL --max-time 60 "$RAW/bust.sh" -o "$TMP" || { echo "[setup] 下载 bust.sh 失败" >&2; exit 1; }
bash "$TMP" "$@"
