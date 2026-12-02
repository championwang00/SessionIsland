#!/usr/bin/env bash
# SessionIsland Claude Code Hook 接收器（P1-3b）
# 读取 Claude Code hook stdin JSON，原子写入 ~/Library/Application Support/SessionIsland/claude-events/<session_id>.json
# 绝不输出审批决策、绝不阻塞、始终 exit 0。
set -u

EVENT_TYPE="${1:-unknown}"
EVENTS_DIR="$HOME/Library/Application Support/SessionIsland/claude-events"
mkdir -p "$EVENTS_DIR" 2>/dev/null || exit 0

/usr/bin/python3 -c '
import json, os, re, sys, time

event_arg = sys.argv[1]
events_dir = sys.argv[2]

raw = sys.stdin.read()
try:
    payload = json.loads(raw) if raw.strip() else {}
except Exception:
    payload = {}

if not isinstance(payload, dict):
    sys.exit(0)

session_id = str(payload.get("session_id") or payload.get("sessionId") or "").strip()
if not session_id:
    sys.exit(0)

safe_id = re.sub(r"[^A-Za-z0-9._-]", "_", session_id)[:128]
event_name = str(payload.get("hook_event_name") or event_arg or "unknown")
notif_type = str(payload.get("notification_type") or "")
tool_name = str(payload.get("tool_name") or "")
message = str(payload.get("message") or "")[:200]
cwd = str(payload.get("cwd") or "")

waiting = False
waiting_for = ""
if event_name == "PermissionRequest":
    waiting = True
    waiting_for = f"permission:{tool_name}" if tool_name else "permission"
elif event_name == "Notification":
    if notif_type in ("permission_prompt", "elicitation_dialog"):
        waiting = True
        waiting_for = notif_type
    elif notif_type == "idle_prompt":
        waiting = False
elif event_name == "Stop":
    waiting = False

record = {
    "session_id": session_id,
    "event": event_name,
    "waiting": waiting,
    "waiting_for": waiting_for,
    "tool_name": tool_name,
    "notification_type": notif_type,
    "message": message,
    "cwd": cwd,
    "ts": time.time(),
}

target = os.path.join(events_dir, f"{safe_id}.json")
tmp = f"{target}.tmp.{os.getpid()}"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(record, f, ensure_ascii=False)
os.replace(tmp, target)
' "$EVENT_TYPE" "$EVENTS_DIR" 2>/dev/null || true

exit 0
