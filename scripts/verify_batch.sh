#!/usr/bin/env bash
# 批次验证闭环：release 构建 → 原地安装+正式签名（R1，复用 build_and_install.sh）→ codesign 严格校验 → AX 状态 → 真相源对照
set -uo pipefail
cd "/Users/chaopiwang/Desktop/session 管理"

echo "== 1. swift build -c release =="
swift build -c release 2>&1 | tail -3 || exit 1

echo "== 2. build_and_install.sh =="
bash scripts/build_and_install.sh >/tmp/si_install.log 2>&1 || { tail -20 /tmp/si_install.log; exit 1; }
tail -2 /tmp/si_install.log

echo "== 3. codesign --verify --strict =="
codesign --verify --strict /Applications/SessionIsland.app && echo "codesign strict: OK" || exit 1
codesign -dv /Applications/SessionIsland.app 2>&1 | grep -E "flags|TeamIdentifier|Authority=Apple Development|Authority=Developer" | head -3

echo "== 4. runtime_status.json =="
sleep 3
grep -E '"effectiveAXTrusted"|"checkedAt"' ~/Library/Application\ Support/SessionIsland/runtime_status.json

echo "== 5. dump-sessions 对照 =="
python3 scripts/verify_truth.py
