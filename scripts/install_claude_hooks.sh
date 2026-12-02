#!/usr/bin/env bash
# 安全安装 SessionIsland Claude Code Hooks（P1-3b，需用户同意）
# 1. 首次运行将 ~/.claude/settings.json 备份至 ~/.claude/settings.json.bak.sessionisland（永不覆盖原始备份）
# 2. 复制轻量接收脚本到 ~/Library/Application Support/SessionIsland/hooks/claude_hook_event.sh
# 3. 幂等合并 PermissionRequest / Notification / Stop，完整保留原 settings.json 所有字段与其他工具 hooks
set -euo pipefail

PROJECT_DIR="/Users/chaopiwang/Desktop/session 管理"
SETTINGS="$HOME/.claude/settings.json"
BACKUP="$HOME/.claude/settings.json.bak.sessionisland"
HOOK_DIR="$HOME/Library/Application Support/SessionIsland/hooks"
HOOK_SCRIPT="$HOOK_DIR/claude_hook_event.sh"
EVENTS_DIR="$HOME/Library/Application Support/SessionIsland/claude-events"

mkdir -p "$HOME/.claude" "$HOOK_DIR" "$EVENTS_DIR"
cp -f "$PROJECT_DIR/scripts/claude_hook_event.sh" "$HOOK_SCRIPT"
chmod +x "$HOOK_SCRIPT"

if [[ -f "$SETTINGS" ]]; then
  if [[ ! -f "$BACKUP" ]]; then
    cp -p "$SETTINGS" "$BACKUP"
    echo "Backed up original settings.json to $BACKUP"
  else
    echo "Original backup already exists at $BACKUP (preserved untouched)"
  fi
fi

/usr/bin/python3 - "$SETTINGS" "$HOOK_SCRIPT" <<'PY'
import json, os, sys

settings_path = sys.argv[1]
hook_script = sys.argv[2]
MARKER = "SessionIsland-Claude-Hook"

if os.path.exists(settings_path):
    with open(settings_path, "r", encoding="utf-8") as f:
        data = json.load(f)
    if not isinstance(data, dict):
        raise SystemExit("settings.json root is not a JSON object")
else:
    data = {}

hooks = data.get("hooks")
if hooks is None:
    hooks = {}
elif not isinstance(hooks, dict):
    raise SystemExit("settings.json hooks is not a JSON object")
data["hooks"] = hooks

def is_ours(entry):
    if not isinstance(entry, dict):
        return False
    for h in entry.get("hooks") or []:
        if isinstance(h, dict):
            cmd = str(h.get("command") or "")
            if MARKER in cmd or "SessionIsland/hooks/claude_hook_event.sh" in cmd:
                return True
    return False

specs = [
    ("PermissionRequest", "*"),
    ("Notification", "*"),
    ("Stop", None),
]

for event_name, matcher in specs:
    lst = hooks.get(event_name)
    if lst is None:
        lst = []
    elif not isinstance(lst, list):
        raise SystemExit(f"hooks.{event_name} is not a list")
    # 先移除旧版 SessionIsland 注册项，确保幂等
    lst = [e for e in lst if not is_ours(e)]
    cmd = f"/bin/sh -c '# {MARKER}; [ -x \"{hook_script}\" ] && \"{hook_script}\" {event_name}; exit 0'"
    entry = {
        "hooks": [
            {
                "type": "command",
                "command": cmd,
                "timeout": 5,
            }
        ]
    }
    if matcher is not None:
        entry = {"matcher": matcher, **entry}
    lst.append(entry)
    hooks[event_name] = lst

tmp = f"{settings_path}.tmp.sessionisland.{os.getpid()}"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(data, f, ensure_ascii=False, indent=2)
    f.write("\n")

# 验证写出的 JSON 合法
with open(tmp, "r", encoding="utf-8") as f:
    json.load(f)

os.replace(tmp, settings_path)
print("Successfully merged SessionIsland hooks (PermissionRequest, Notification, Stop) into", settings_path)
PY
