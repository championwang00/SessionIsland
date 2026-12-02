#!/usr/bin/env bash
# 只读环境自检：对 5 个客户端 App 与 SessionIsland.app 执行 codesign --verify --strict。
# 严格只读（R4）：不修改、不退出、不重启任何 App，不写入 /Applications。
set -uo pipefail

APPS=(
  "/Applications/Antigravity.app"
  "/Applications/Antigravity IDE.app"
  "/Applications/ChatGPT.app"
  "/Applications/Grok Bot.app"
  "/Applications/DeepSeek Harness.app"
  "/Applications/Claude.app"
  "/Applications/SessionIsland.app"
)

fail=0
printf '%-40s %s\n' "App" "codesign --verify --strict"
printf '%-40s %s\n' "---" "--------------------------"
for app in "${APPS[@]}"; do
  if [[ ! -d "$app" ]]; then
    printf '%-40s %s\n' "$(basename "$app")" "(未安装，跳过)"
    continue
  fi
  if out="$(codesign --verify --strict "$app" 2>&1)"; then
    printf '%-40s %s\n' "$(basename "$app")" "OK"
  else
    fail=1
    printf '%-40s %s\n' "$(basename "$app")" "FAIL: $(echo "$out" | tr '\n' ' ' | cut -c1-160)"
  fi
done

if [[ $fail -ne 0 ]]; then
  echo
  echo "注意：存在签名校验失败的 App。Antigravity 系列若失败，见 docs/OPTIMIZATION_PLAN.md §1.0，需用户手动修复（Agent 不得自行处理）。"
fi
exit 0
