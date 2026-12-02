#!/usr/bin/env bash
# 一键卸载 SessionIsland 在 ~/.claude/settings.json 中注册的 Hooks
# 严格按 SessionIsland 标识仅移除本工具的 hook 项，绝不触碰其他配置与其他工具的 hooks。
set -euo pipefail

SETTINGS="$HOME/.claude/settings.json"
HOOK_DIR="$HOME/Library/Application Support/SessionIsland/hooks"
EVENTS_DIR="$HOME/Library/Application Support/SessionIsland/claude-events"

if [[ -f "$SETTINGS" ]]; then
  /usr/bin/python3 - "$SETTINGS" <<'PY'
import json, os, sys

settings_path = sys.argv[1]
MARKER = "SessionIsland-Claude-Hook"

with open(settings_path, "r", encoding="utf-8") as f:
    data = json.load(f)

hooks = data.get("hooks")
removed = 0
if isinstance(hooks, dict):
    for event_name in list(hooks.keys()):
        lst = hooks.get(event_name)
        if not isinstance(lst, list):
            continue
        new_lst = []
        for entry in lst:
            is_ours = False
            if isinstance(entry, dict):
                for h in entry.get("hooks") or []:
                    if isinstance(h, dict):
                        cmd = str(h.get("command") or "")
                        if MARKER in cmd or "SessionIsland/hooks/claude_hook_event.sh" in cmd:
                            is_ours = True
                            break
            if is_ours:
                removed += 1
            else:
                new_lst.append(entry)
        hooks[event_name] = new_lst

tmp = f"{settings_path}.tmp.sessionisland.uninstall.{os.getpid()}"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(data, f, ensure_ascii=False, indent=2)
    f.write("\n")

with open(tmp, "r", encoding="utf-8") as f:
    json.load(f)

os.replace(tmp, settings_path)
print(f"Removed {removed} SessionIsland hook entries from {settings_path}; all other settings preserved.")
PY
else
  echo "No $SETTINGS found; nothing to edit."
fi

rm -rf "$EVENTS_DIR" "$HOOK_DIR"
echo "Cleaned $EVENTS_DIR and $HOOK_DIR."
