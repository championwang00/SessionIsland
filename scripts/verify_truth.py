#!/usr/bin/env python3
"""只读对照：SessionIsland --dump-sessions 与各客户端官方真相源逐条比对。
不写入任何客户端文件；SQLite 以 mode=ro 打开（不使用 immutable=1，R6）。
"""
import json, os, re, sqlite3, subprocess, sys, glob

HOME = os.path.expanduser("~")
BIN = "/Applications/SessionIsland.app/Contents/MacOS/SessionIsland"


def ro(path):
    return sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=1.0)


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except PermissionError:
        return True
    except Exception:
        return False


def dump():
    out = subprocess.run([BIN, "--dump-sessions"], capture_output=True, text=True, timeout=60).stdout
    start = out.find("[")
    return json.loads(out[start:]) if start >= 0 else []


def claude_truth():
    res = {}
    for f in glob.glob(f"{HOME}/.claude/sessions/*.json"):
        try:
            d = json.load(open(f))
        except Exception:
            continue
        pid = d.get("pid")
        if not isinstance(pid, int) or not alive(pid):
            continue
        if d.get("kind") not in (None, "interactive"):
            continue
        st = d.get("status")
        phase = {"busy": "running", "waiting": "waitingInput"}.get(st)
        key = d.get("hostSessionId") or d.get("sessionId")
        res[key] = (phase, st, d.get("waitingFor"), (d.get("name") or "")[:30])
    return res


def antigravity_truth():
    db = f"{HOME}/.gemini/antigravity/conversation_summaries.db"
    res = {}
    if not os.path.exists(db):
        return res
    con = ro(db)
    rows = con.execute(
        "select conversation_id,title,status,not_fully_idle,last_modified_time from conversation_summaries "
        "where killed=0 and nesting_depth=0 order by last_modified_time desc limit 200").fetchall()
    for cid, title, status, nfi, lmt in rows:
        ann = f"{HOME}/.gemini/antigravity/annotations/{cid}.pbtxt"
        view = 0
        marked = False
        archived = False
        if os.path.exists(ann):
            t = open(ann, encoding="utf-8", errors="replace").read()
            m = re.search(r"last_user_view_time:\s*\{\s*seconds:\s*(\d+)", t)
            view = int(m.group(1)) if m else 0
            marked = bool(re.search(r"marked_as_unread:\s*true", t))
            archived = bool(re.search(r"archived:\s*true", t))
        if archived:
            continue
        import datetime
        try:
            lm = int(datetime.datetime.fromisoformat(lmt.replace("Z", "+00:00")).timestamp())
        except Exception:
            lm = 0
        running = status in ("CASCADE_RUN_STATUS_RUNNING", "CASCADE_RUN_STATUS_BUSY", "CASCADE_RUN_STATUS_CANCELING") or bool(nfi)
        unread = marked or lm > view
        phase = "running" if running else ("completedUnread" if unread else None)
        if phase:
            res[cid] = (phase, status, nfi, (title or "")[:30])
    return res


def codex_truth():
    db = f"{HOME}/.codex/sqlite/codex.db"
    res = {}
    if os.path.exists(db):
        for (tid,) in ro(db).execute("select thread_id from active_chat_turns").fetchall():
            res[tid] = ("running", "active_chat_turns")
    return res


def main():
    items = dump()
    by_provider = {}
    for it in items:
        by_provider.setdefault(it["provider"], []).append(it)
    print(f"== dump-sessions: {len(items)} 条 ==")
    for it in items:
        print(f"  [{it['provider']:<11}] {it['phase']:<15} {it['rawId'][:44]:<44} {it['title'][:34]}")

    mism = 0
    print("\n== Claude（~/.claude/sessions 存活进程）==")
    ct = claude_truth()
    island = {it["rawId"]: it["phase"] for it in by_provider.get("claude", [])}
    for k, (phase, st, wf, name) in ct.items():
        ip = island.get(k)
        ok = (phase is None and ip in (None, "completedUnread", "idleRead")) or ip == phase
        mism += 0 if ok else 1
        print(f"  {'✅' if ok else '❌'} {k[:44]:<44} 官方={st}/{wf} → 期望 {phase} · 灵动岛 {ip} · {name}")
    for k, ip in island.items():
        if k not in ct and ip in ("running", "waitingInput"):
            mism += 1
            print(f"  ❌ {k} 灵动岛 {ip} 但无存活注册表进程")

    print("\n== Antigravity（conversation_summaries.db + annotations）==")
    at = antigravity_truth()
    island = {it["rawId"]: it["phase"] for it in by_provider.get("antigravity", [])}
    for k, (phase, st, nfi, title) in at.items():
        ip = island.get(k)
        ok = ip == phase or (ip == "waitingInput")
        mism += 0 if ok else 1
        print(f"  {'✅' if ok else '❌'} {k[:36]} 官方={st}/nfi={nfi} → {phase} · 灵动岛 {ip} · {title}")
    for k, ip in island.items():
        if k not in at:
            print(f"  {'⚠️ ' if ip != 'waitingInput' else 'ℹ️ '} {k[:36]} 灵动岛 {ip}，官方无 running/unread（waitingInput 来自 transcript/AX）")
            if ip != "waitingInput":
                mism += 1

    print("\n== Codex/GPT（active_chat_turns）==")
    xt = codex_truth()
    island = {it["rawId"]: it["phase"] for it in by_provider.get("gpt", [])}
    for k in xt:
        ip = island.get(k)
        ok = ip in ("running", "waitingInput")
        mism += 0 if ok else 1
        print(f"  {'✅' if ok else '❌'} {k} active_chat_turns · 灵动岛 {ip}")
    for k, ip in island.items():
        if k not in xt:
            print(f"  ℹ️  {k} 灵动岛 {ip}（非 active_chat_turns 来源：rollout/未读/自动化）")

    print(f"\n不一致条目数：{mism}")


if __name__ == "__main__":
    main()
