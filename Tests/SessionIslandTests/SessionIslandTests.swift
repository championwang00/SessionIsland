import Foundation
import SQLite3
import XCTest
@testable import SessionIslandCore

final class SessionIslandTests: XCTestCase {

    private var tempHome: URL!

    override func setUpWithError() throws {
        tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionIslandTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempHome {
            try? FileManager.default.removeItem(at: tempHome)
        }
    }

    // MARK: - Helpers

    private func writeText(_ relPath: String, _ content: String) throws -> String {
        let url = tempHome.appendingPathComponent(relPath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
        return url.path
    }

    private func writeJSON(_ relPath: String, _ obj: Any) throws -> String {
        let url = tempHome.appendingPathComponent(relPath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted])
        try data.write(to: url, options: .atomic)
        return url.path
    }

    private func execSQL(_ relPath: String, _ statements: [String]) throws -> String {
        let url = tempHome.appendingPathComponent(relPath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        for sql in statements {
            var errMsg: UnsafeMutablePointer<CChar>?
            let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
            if rc != SQLITE_OK {
                let msg = errMsg.map { String(cString: $0) } ?? "unknown"
                sqlite3_free(errMsg)
                XCTFail("SQL failed: \(msg) for \(sql)")
            }
        }
        return url.path
    }

    private func base32Lower(_ s: String) -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567")
        let bytes = Array(s.utf8)
        var out = ""
        var buffer = 0
        var bitsLeft = 0
        for b in bytes {
            buffer = (buffer << 8) | Int(b)
            bitsLeft += 8
            while bitsLeft >= 5 {
                bitsLeft -= 5
                out.append(alphabet[(buffer >> bitsLeft) & 0x1F])
            }
        }
        if bitsLeft > 0 {
            out.append(alphabet[(buffer << (5 - bitsLeft)) & 0x1F])
        }
        return out
    }

    // MARK: - 1. Claude 五场景黄金测试（注册表 / 桌面记录 / Hook / Cowork / 过滤）

    func testClaudeGoldenFixtures() throws {
        let acct = "11111111-2222-3333-4444-555555555555"
        let nowMs = Date().timeIntervalSince1970 * 1000.0
        _ = try writeJSON("Library/Application Support/Claude/config.json", [
            "lastKnownAccountUuid": acct
        ])

        // 注册表：使用当前测试进程 pid + 真实启动时间，避免被 PID 复用防护过滤
        let myPid = getpid()
        let bsd = ProcessFDScanner.bsdInfo(pid: myPid)
        let utcFmt = DateFormatter()
        utcFmt.locale = Locale(identifier: "en_US_POSIX")
        utcFmt.timeZone = TimeZone(secondsFromGMT: 0)
        utcFmt.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        let procStartStr = utcFmt.string(from: Date(timeIntervalSince1970: TimeInterval(bsd?.startSeconds ?? UInt64(Date().timeIntervalSince1970))))

        // (a) busy 注册表 -> running
        _ = try writeJSON(".claude/sessions/\(myPid).json", [
            "pid": Int(myPid),
            "sessionId": "cli-busy-1",
            "hostSessionId": "local_busy-1",
            "cwd": "/tmp/demo",
            "status": "busy",
            "kind": "interactive",
            "entrypoint": "claude-desktop",
            "procStart": procStartStr,
            "name": "正在跑的任务",
            "updatedAt": nowMs
        ])

        // 桌面记录 1: busy 对应
        _ = try writeJSON("Library/Application Support/Claude/claude-code-sessions/\(acct)/org1/local_busy-1.json", [
            "sessionId": "local_busy-1",
            "cliSessionId": "cli-busy-1",
            "title": "正在跑的任务",
            "cwd": "/tmp/demo",
            "isArchived": false,
            "lastActivityAt": nowMs,
            "lastFocusedAt": nowMs - 10_000
        ])

        // 桌面记录 2: Hook PermissionRequest 触发待审批 -> waitingInput
        _ = try writeJSON("Library/Application Support/Claude/claude-code-sessions/\(acct)/org1/local_hook-wait.json", [
            "sessionId": "local_hook-wait",
            "cliSessionId": "cli-hook-wait",
            "title": "等待工具审批",
            "cwd": "/tmp/demo",
            "isArchived": false,
            "turnOpenAt": nowMs - 5_000,
            "lastActivityAt": nowMs - 2_000,
            "lastFocusedAt": nowMs - 20_000
        ])
        _ = try writeJSON("Library/Application Support/SessionIsland/claude-events/cli-hook-wait.json", [
            "session_id": "cli-hook-wait",
            "event": "PermissionRequest",
            "waiting": true,
            "waiting_for": "permission:Bash",
            "ts": (nowMs - 1_000) / 1000.0
        ])

        // 桌面记录 3: lastTurnEdgeAt > lastFocusedAt -> completedUnread（且为 local_busy-1 派生的同端副会话）
        _ = try writeJSON("Library/Application Support/Claude/claude-code-sessions/\(acct)/org1/local_unread-1.json", [
            "sessionId": "local_unread-1",
            "cliSessionId": "cli-unread-1",
            "title": "已完成的未读任务",
            "cwd": "/tmp/demo",
            "isArchived": false,
            "lastActivityAt": nowMs - 30_000,
            "lastTurnEdgeAt": nowMs - 30_000,
            "lastFocusedAt": nowMs - 60_000,
            "spawnedFrom": [
                "sessionId": "local_busy-1",
                "sideSession": true,
                "name": "sub-task"
            ]
        ])

        // 桌面记录 4: archived -> 必须过滤
        _ = try writeJSON("Library/Application Support/Claude/claude-code-sessions/\(acct)/org1/local_arch-1.json", [
            "sessionId": "local_arch-1",
            "title": "归档任务",
            "isArchived": true,
            "turnOpenAt": nowMs,
            "lastActivityAt": nowMs
        ])

        // Cowork 记录: 未完成 -> running; sessionType == "agent" -> 必须过滤
        _ = try writeJSON("Library/Application Support/Claude/local-agent-mode-sessions/\(acct)/org1/local_cw-1.json", [
            "sessionId": "local_cw-1",
            "title": "Cowork 协作任务",
            "isArchived": false,
            "isAgentCompleted": false,
            "lastActivityAt": nowMs
        ])
        _ = try writeJSON("Library/Application Support/Claude/local-agent-mode-sessions/\(acct)/org1/local_cw-agent.json", [
            "sessionId": "local_cw-agent",
            "title": "子代理",
            "sessionType": "agent",
            "isArchived": false,
            "isAgentCompleted": false,
            "lastActivityAt": nowMs
        ])

        // 纯 CLI 历史 jsonl 包含 [Request interrupted by user]：无存活进程 -> 绝不能判 running，标题也不得被污染
        _ = try writeText(".claude/projects/-tmp-demo/cli-interrupted.jsonl", """
        {"type":"user","timestamp":"2026-12-02T10:00:00Z","message":{"content":"[Request interrupted by user]"}}
        """)

        let provider = ClaudeProvider(
            homeDirectory: tempHome.path,
            enableLiveAX: false,
            assumeDesktopAppAliveForTesting: true
        )
        let items = try XCTUnwrap(provider.collect(frontmostBundleId: nil, preferences: AppPreferences.shared, includeIdleHistory: true))
        let byId = Dictionary(uniqueKeysWithValues: items.map { ($0.rawId, $0) })

        XCTAssertEqual(byId["local_busy-1"]?.phase, .running)
        XCTAssertEqual(byId["local_busy-1"]?.deepLinkURL, "claude://code/continue?session=local_busy-1&source=spotlight")
        XCTAssertEqual(byId["local_hook-wait"]?.phase, .waitingInput)
        XCTAssertEqual(byId["local_hook-wait"]?.deepLinkURL, "claude://code/continue?session=local_hook-wait&source=spotlight")
        XCTAssertEqual(byId["local_unread-1"]?.phase, .completedUnread)
        XCTAssertEqual(byId["local_unread-1"]?.parentKey, "claude:local_busy-1")
        XCTAssertNil(byId["local_arch-1"])
        XCTAssertEqual(byId["local_cw-1"]?.phase, .running)
        XCTAssertNil(byId["local_cw-agent"])
        XCTAssertNotEqual(byId["cli-interrupted"]?.phase, .running)
        XCTAssertFalse(byId["cli-interrupted"]?.title.contains("[Request interrupted") ?? false)
    }

    // MARK: - 2. Antigravity 黄金测试（SQLite + .pbtxt + transcript ask_question）

    func testAntigravityGoldenFixtures() throws {
        _ = try execSQL(".gemini/antigravity/conversation_summaries.db", [
            """
            CREATE TABLE conversation_summaries (
                conversation_id TEXT,
                parent_conversation_id TEXT,
                title TEXT,
                preview TEXT,
                step_count INTEGER,
                last_modified_time TEXT,
                workspace_uris TEXT,
                status TEXT,
                project_id TEXT,
                not_fully_idle INTEGER,
                last_user_input_time TEXT,
                killed INTEGER,
                nesting_depth INTEGER
            );
            """,
            "INSERT INTO conversation_summaries VALUES ('cid-run', NULL, 'AG运行中', '执行中', 12, '2026-12-02 10:00:00+00:00', '[]', 'CASCADE_RUN_STATUS_RUNNING', 'proj-1', 1, '2026-12-02 09:55:00+00:00', 0, 0);",
            "INSERT INTO conversation_summaries VALUES ('cid-ask', NULL, 'AG待回答', '提问', 5, '2026-12-02 10:00:00+00:00', '[]', 'CASCADE_RUN_STATUS_IDLE', 'proj-1', 0, '2026-12-02 09:50:00+00:00', 0, 0);",
            "INSERT INTO conversation_summaries VALUES ('cid-unread', NULL, 'AG未读', '完成了', 8, '2026-12-02 10:00:00+00:00', '[]', 'CASCADE_RUN_STATUS_IDLE', 'proj-1', 0, '2026-12-02 09:50:00+00:00', 0, 0);"
        ])

        // cid-ask 已经看过（last_user_view_time > last_modified），但末尾仍是 ask_question -> A8 仍为 waitingInput
        _ = try writeText(".gemini/antigravity/annotations/cid-ask.pbtxt", "last_user_view_time: { seconds: 1999999999 }\n")
        _ = try writeText(".gemini/antigravity/brain/cid-ask/.system_generated/logs/transcript.jsonl", """
        {"source":"USER_EXPLICIT","type":"USER_INPUT"}
        {"source":"MODEL","type":"PLANNER_RESPONSE","tool_calls":[{"name":"ask_question","args":{}}]}
        """)

        // cid-unread: last_user_view_time < last_modified -> completedUnread
        _ = try writeText(".gemini/antigravity/annotations/cid-unread.pbtxt", "last_user_view_time: { seconds: 1700000000 }\n")

        let provider = AntigravityProvider(homeDirectory: tempHome.path, enableLiveAX: false)
        let items = try XCTUnwrap(provider.collect(frontmostBundleId: nil, preferences: AppPreferences.shared, includeIdleHistory: true))
        let byId = Dictionary(uniqueKeysWithValues: items.map { ($0.rawId, $0) })

        XCTAssertEqual(byId["cid-run"]?.phase, .running)
        XCTAssertEqual(byId["cid-ask"]?.phase, .waitingInput)
        XCTAssertEqual(byId["cid-unread"]?.phase, .completedUnread)
    }

    // MARK: - 3. Codex/GPT 黄金测试（active_chat_turns + call_id 配对 + UTF-8 readTail）

    func testCodexGoldenFixtures() throws {
        CodexGPTProvider.resetTransientStateForTesting()
        let nowSec = Date().timeIntervalSince1970
        let openRollout = try writeText(".codex/rollout-open.jsonl", """
        {"type":"event_msg","payload":{"type":"task_started"}}
        {"type":"response_item","payload":{"type":"function_call","call_id":"call_1"}}
        """)
        let doneRollout = try writeText(".codex/rollout-done.jsonl", """
        {"type":"event_msg","payload":{"type":"task_started"}}
        {"type":"response_item","payload":{"type":"function_call","call_id":"call_2"}}
        {"type":"response_item","payload":{"type":"function_call_output","call_id":"call_2"}}
        {"type":"event_msg","payload":{"type":"task_complete","last_agent_message":"已全部完成"}}
        """)

        _ = try execSQL(".codex/state_5.sqlite", [
            "CREATE TABLE threads (id TEXT, rollout_path TEXT, updated_at REAL, source TEXT, cwd TEXT, title TEXT, preview TEXT, archived INTEGER, attached_thread_parent_id TEXT);",
            "CREATE TABLE thread_read_receipts (thread_id TEXT, first_unread_turn TEXT);",
            "INSERT INTO threads VALUES ('th-open', '\(openRollout)', \(nowSec), 'cli', '/tmp/proj', '长构建任务', 'running', 0, NULL);",
            "INSERT INTO threads VALUES ('th-done', '\(doneRollout)', \(nowSec), 'cli', '/tmp/proj', '已完结任务', 'done', 0, NULL);"
        ])
        _ = try execSQL(".codex/sqlite/codex.db", [
            "CREATE TABLE local_thread_catalog (host_id TEXT, thread_id TEXT, display_title TEXT, cwd TEXT, conversation_origin TEXT, chatgpt_async_status INTEGER, source_updated_at REAL, missing_candidate INTEGER, thread_source TEXT);",
            "CREATE TABLE local_thread_catalog_hosts (host_id TEXT, host_kind TEXT);",
            "CREATE TABLE active_chat_turns (thread_id TEXT, observed_at_ms REAL);",
            "CREATE TABLE live_visualization_suggestions (thread_id TEXT, status TEXT);",
            "CREATE TABLE inbox_items (title TEXT, description TEXT, thread_id TEXT, created_at REAL, read_at REAL);",
            "CREATE TABLE automation_runs (thread_id TEXT, status TEXT, read_at REAL, thread_title TEXT, inbox_title TEXT, inbox_summary TEXT, updated_at REAL);",
            "INSERT INTO local_thread_catalog_hosts VALUES ('chatgpt:cloud', 'chatgpt');",
            "INSERT INTO local_thread_catalog_hosts VALUES ('ssh:devbox', 'ssh');",
            "INSERT INTO local_thread_catalog VALUES ('chatgpt:cloud', 'cloud-async-1', '云端异步任务', NULL, 'cloud', 3, \(nowSec), 0, NULL);",
            "INSERT INTO local_thread_catalog VALUES ('chatgpt:cloud', '6b100ac4-37c0-83e9-984b-880eec451b59', '拍摄指南计划', NULL, 'tpp', 0, \(nowSec), 0, NULL);",
            "INSERT INTO local_thread_catalog VALUES ('ssh:devbox', 'ssh-thread-1', '远程开发任务', '/srv/app', NULL, 0, \(nowSec), 0, NULL);"
        ])

        let providerAlive = CodexGPTProvider(homeDirectory: tempHome.path, assumeHostAliveForTesting: true, enableLiveAX: false)
        let aliveItems = try XCTUnwrap(providerAlive.collect(frontmostBundleId: nil, preferences: AppPreferences.shared, includeIdleHistory: true))
        let aliveById = Dictionary(uniqueKeysWithValues: aliveItems.map { ($0.rawId, $0) })
        XCTAssertEqual(aliveById["th-open"]?.phase, .running)
        XCTAssertEqual(aliveById["th-open"]?.deepLinkURL, "codex://threads/th-open")
        XCTAssertNil(aliveById["th-open"]?.fallbackWebURL)
        XCTAssertEqual(aliveById["th-done"]?.phase, .idleRead)
        XCTAssertEqual(aliveById["cloud-async-1"]?.phase, .running)
        XCTAssertEqual(aliveById["cloud-async-1"]?.explain?.contains("chatgpt_async_status=3"), true)
        XCTAssertNil(aliveById["6b100ac4-37c0-83e9-984b-880eec451b59"]?.deepLinkURL)
        XCTAssertEqual(aliveById["6b100ac4-37c0-83e9-984b-880eec451b59"]?.fallbackWebURL, "https://chatgpt.com/c/6b100ac4-37c0-83e9-984b-880eec451b59")
        XCTAssertEqual(aliveById["ssh-thread-1"]?.deepLinkURL, "codex://threads/ssh-thread-1?hostId=ssh%3Adevbox")

        // 宿主退出后，不再误判 running（A3）
        ViewReceiptStore.shared.clearRunning(key: "gpt:th-open")
        let providerDead = CodexGPTProvider(homeDirectory: tempHome.path, assumeHostAliveForTesting: false, enableLiveAX: false)
        let deadItems = try XCTUnwrap(providerDead.collect(frontmostBundleId: nil, preferences: AppPreferences.shared, includeIdleHistory: true))
        let deadById = Dictionary(uniqueKeysWithValues: deadItems.map { ($0.rawId, $0) })
        XCTAssertNotEqual(deadById["th-open"]?.phase, .running)

        // A5 UTF-8 截断安全测试
        let chinesePrefix = String(repeating: "中文测试字符", count: 600)
        let utf8File = try writeText(".codex/utf8-cut.jsonl", chinesePrefix + "\n{\"ok\":true}\n")
        let tail = FileLockProbe.readTail(path: utf8File, maxBytes: 100)
        XCTAssertNotNil(tail)
        XCTAssertTrue(tail?.contains("{\"ok\":true}") == true)
    }

    func testCodexLiveAXSidebarMerge() throws {
        CodexGPTProvider.resetTransientStateForTesting()
        let nowSec = Date().timeIntervalSince1970
        _ = try execSQL(".codex/state_5.sqlite", [
            "CREATE TABLE threads (id TEXT, rollout_path TEXT, updated_at REAL, source TEXT, cwd TEXT, title TEXT, preview TEXT, archived INTEGER, attached_thread_parent_id TEXT);",
            "CREATE TABLE thread_read_receipts (thread_id TEXT, first_unread_turn TEXT);"
        ])
        _ = try execSQL(".codex/sqlite/codex.db", [
            "CREATE TABLE local_thread_catalog (host_id TEXT, thread_id TEXT, display_title TEXT, cwd TEXT, conversation_origin TEXT, chatgpt_async_status INTEGER, source_updated_at REAL, missing_candidate INTEGER, thread_source TEXT);",
            "CREATE TABLE local_thread_catalog_hosts (host_id TEXT, host_kind TEXT);",
            "CREATE TABLE active_chat_turns (thread_id TEXT, observed_at_ms REAL);",
            "CREATE TABLE live_visualization_suggestions (thread_id TEXT, status TEXT);",
            "CREATE TABLE inbox_items (title TEXT, description TEXT, thread_id TEXT, created_at REAL, read_at REAL);",
            "CREATE TABLE automation_runs (thread_id TEXT, status TEXT, read_at REAL, thread_title TEXT, inbox_title TEXT, inbox_summary TEXT, updated_at REAL);",
            "INSERT INTO local_thread_catalog_hosts VALUES ('chatgpt:cloud', 'chatgpt');",
            "INSERT INTO local_thread_catalog VALUES ('chatgpt:cloud', '6b100ac4-37c0-83e9-984b-880eec451b59', '拍摄指南计划', NULL, 'tpp', 0, \(nowSec), 0, NULL);",
            "INSERT INTO local_thread_catalog VALUES ('chatgpt:cloud', 'old-cloud-dup', '拍摄指南计划', NULL, 'tpp', 0, \(nowSec - 3600), 0, NULL);",
            "INSERT INTO local_thread_catalog VALUES ('chatgpt:cloud', 'wait-cloud-1', '等待确认的云端对话', NULL, 'tpp', 0, \(nowSec), 0, NULL);"
        ])

        ViewReceiptStore.shared.clearRunning(key: "gpt:6b100ac4-37c0-83e9-984b-880eec451b59")
        ViewReceiptStore.shared.clearRunning(key: "gpt:old-cloud-dup")
        ViewReceiptStore.shared.clearRunning(key: "gpt:wait-cloud-1")

        let override: [String: LiveSidebarStatus] = [
            "拍摄指南计划": LiveSidebarStatus(rawTitle: "拍摄指南计划", isWorking: true, isWaitingInput: false),
            "全新未入库云端会话": LiveSidebarStatus(rawTitle: "全新未入库云端会话", isWorking: true, isWaitingInput: false),
            "等待确认的云端对话": LiveSidebarStatus(rawTitle: "等待确认的云端对话", isWorking: false, isWaitingInput: true)
        ]

        let provider = CodexGPTProvider(
            homeDirectory: tempHome.path,
            assumeHostAliveForTesting: true,
            enableLiveAX: false,
            liveSidebarOverride: override
        )
        let items = try XCTUnwrap(provider.collect(frontmostBundleId: nil, preferences: AppPreferences.shared, includeIdleHistory: true))
        let byId = Dictionary(uniqueKeysWithValues: items.map { ($0.rawId, $0) })

        // 1. 既有云端对话因侧栏 AX 处理中进入 running，且不生成 codex://threads 深链
        XCTAssertEqual(byId["6b100ac4-37c0-83e9-984b-880eec451b59"]?.phase, .running)
        XCTAssertEqual(byId["6b100ac4-37c0-83e9-984b-880eec451b59"]?.explain?.contains("AX sidebar live working"), true)
        XCTAssertNil(byId["6b100ac4-37c0-83e9-984b-880eec451b59"]?.deepLinkURL)

        // 2. 同名旧云端对话不被误标为 running
        XCTAssertEqual(byId["old-cloud-dup"]?.phase, .idleRead)

        // 3. 未入库的新建云端对话合成 running 条目
        let synth = byId["live:全新未入库云端会话"]
        XCTAssertEqual(synth?.phase, .running)
        XCTAssertNil(synth?.deepLinkURL)
        XCTAssertFalse((synth?.explain ?? "").isEmpty)

        // 4. waitingInput 侧栏状态
        XCTAssertEqual(byId["wait-cloud-1"]?.phase, .waitingInput)
        XCTAssertEqual(byId["wait-cloud-1"]?.explain?.contains("AX sidebar live waiting"), true)
    }

    func testCodexUnseenBackgroundCompletionLifecycle() throws {
        CodexGPTProvider.resetTransientStateForTesting()
        let nowSec = Date().timeIntervalSince1970
        _ = try execSQL(".codex/state_5.sqlite", [
            "CREATE TABLE threads (id TEXT, rollout_path TEXT, updated_at REAL, source TEXT, cwd TEXT, title TEXT, preview TEXT, archived INTEGER, attached_thread_parent_id TEXT);",
            "CREATE TABLE thread_read_receipts (thread_id TEXT, first_unread_turn TEXT);"
        ])
        _ = try execSQL(".codex/sqlite/codex.db", [
            "CREATE TABLE local_thread_catalog (host_id TEXT, thread_id TEXT, display_title TEXT, cwd TEXT, conversation_origin TEXT, chatgpt_async_status INTEGER, source_updated_at REAL, missing_candidate INTEGER, thread_source TEXT);",
            "CREATE TABLE local_thread_catalog_hosts (host_id TEXT, host_kind TEXT);",
            "CREATE TABLE active_chat_turns (thread_id TEXT, observed_at_ms REAL);",
            "CREATE TABLE live_visualization_suggestions (thread_id TEXT, status TEXT);",
            "CREATE TABLE inbox_items (title TEXT, description TEXT, thread_id TEXT, created_at REAL, read_at REAL);",
            "CREATE TABLE automation_runs (thread_id TEXT, status TEXT, read_at REAL, thread_title TEXT, inbox_title TEXT, inbox_summary TEXT, updated_at REAL);",
            "INSERT INTO local_thread_catalog_hosts VALUES ('chatgpt:cloud', 'chatgpt');",
            "INSERT INTO local_thread_catalog VALUES ('chatgpt:cloud', '6b100ac4-37c0-83e9-984b-880eec451b59', '拍摄指南计划', NULL, 'tpp', 0, \(nowSec), 0, NULL);",
            "INSERT INTO local_thread_catalog VALUES ('chatgpt:cloud', 'focused-cloud-1', '当前正看的对话', NULL, 'tpp', 0, \(nowSec), 0, NULL);"
        ])

        ViewReceiptStore.shared.clearRunning(key: "gpt:6b100ac4-37c0-83e9-984b-880eec451b59")
        ViewReceiptStore.shared.clearRunning(key: "gpt:focused-cloud-1")

        // 1. 后台运行中（用户当前在 Antigravity）
        let pRunning = CodexGPTProvider(
            homeDirectory: tempHome.path,
            assumeHostAliveForTesting: true,
            enableLiveAX: false,
            liveSidebarOverride: [
                "拍摄指南计划": LiveSidebarStatus(rawTitle: "拍摄指南计划", isWorking: true, isWaitingInput: false)
            ],
            activeWindowTitleOverride: "拍摄指南计划"
        )
        let r1 = try XCTUnwrap(pRunning.collect(frontmostBundleId: "com.google.antigravity", preferences: AppPreferences.shared, includeIdleHistory: true))
        let by1 = Dictionary(uniqueKeysWithValues: r1.map { ($0.rawId, $0) })
        XCTAssertEqual(by1["6b100ac4-37c0-83e9-984b-880eec451b59"]?.phase, .running)

        // 2. 运行结束（清除 3.5s grace），前台仍是 Antigravity -> 进入 completedUnread（「未读/待看」）
        ViewReceiptStore.shared.clearRunning(key: "gpt:6b100ac4-37c0-83e9-984b-880eec451b59")
        let pStopped = CodexGPTProvider(
            homeDirectory: tempHome.path,
            assumeHostAliveForTesting: true,
            enableLiveAX: false,
            liveSidebarOverride: [:],
            activeWindowTitleOverride: "拍摄指南计划"
        )
        let r2 = try XCTUnwrap(pStopped.collect(frontmostBundleId: "com.google.antigravity", preferences: AppPreferences.shared, includeIdleHistory: true))
        let by2 = Dictionary(uniqueKeysWithValues: r2.map { ($0.rawId, $0) })
        XCTAssertEqual(by2["6b100ac4-37c0-83e9-984b-880eec451b59"]?.phase, .completedUnread)
        XCTAssertEqual(by2["6b100ac4-37c0-83e9-984b-880eec451b59"]?.explain?.contains("unseen completion"), true)

        // 3. 切到 ChatGPT.app，但当前窗口停在「另一个对话」-> 仍保留 completedUnread
        let pOtherWin = CodexGPTProvider(
            homeDirectory: tempHome.path,
            assumeHostAliveForTesting: true,
            enableLiveAX: false,
            liveSidebarOverride: [:],
            activeWindowTitleOverride: "另一个对话"
        )
        let r3 = try XCTUnwrap(pOtherWin.collect(frontmostBundleId: "com.openai.codex", preferences: AppPreferences.shared, includeIdleHistory: true))
        let by3 = Dictionary(uniqueKeysWithValues: r3.map { ($0.rawId, $0) })
        XCTAssertEqual(by3["6b100ac4-37c0-83e9-984b-880eec451b59"]?.phase, .completedUnread)

        // 4. 在 ChatGPT.app 中切回「拍摄指南计划」-> 自动消掉未读，变为 idleRead
        let r4 = try XCTUnwrap(pStopped.collect(frontmostBundleId: "com.openai.codex", preferences: AppPreferences.shared, includeIdleHistory: true))
        let by4 = Dictionary(uniqueKeysWithValues: r4.map { ($0.rawId, $0) })
        XCTAssertEqual(by4["6b100ac4-37c0-83e9-984b-880eec451b59"]?.phase, .idleRead)

        // 5. 若对话结束瞬间用户本就在 ChatGPT 前台看该对话 -> 直接变为 idleRead，绝不产生假未读
        let pFocusedRunning = CodexGPTProvider(
            homeDirectory: tempHome.path,
            assumeHostAliveForTesting: true,
            enableLiveAX: false,
            liveSidebarOverride: [
                "当前正看的对话": LiveSidebarStatus(rawTitle: "当前正看的对话", isWorking: true, isWaitingInput: false)
            ],
            activeWindowTitleOverride: "当前正看的对话"
        )
        _ = try XCTUnwrap(pFocusedRunning.collect(frontmostBundleId: "com.openai.codex", preferences: AppPreferences.shared, includeIdleHistory: true))
        ViewReceiptStore.shared.clearRunning(key: "gpt:focused-cloud-1")
        let pFocusedDone = CodexGPTProvider(
            homeDirectory: tempHome.path,
            assumeHostAliveForTesting: true,
            enableLiveAX: false,
            liveSidebarOverride: [:],
            activeWindowTitleOverride: "当前正看的对话"
        )
        let r5 = try XCTUnwrap(pFocusedDone.collect(frontmostBundleId: "com.openai.codex", preferences: AppPreferences.shared, includeIdleHistory: true))
        let by5 = Dictionary(uniqueKeysWithValues: r5.map { ($0.rawId, $0) })
        XCTAssertEqual(by5["focused-cloud-1"]?.phase, .idleRead)
    }

    func testCodexRenamedCloudChatDoesNotLeaveGhostSessionAndLongTitleAckClears() throws {
        CodexGPTProvider.resetTransientStateForTesting()
        let nowSec = Date().timeIntervalSince1970
        _ = try execSQL(".codex/state_5.sqlite", [
            "CREATE TABLE threads (id TEXT, rollout_path TEXT, updated_at REAL, source TEXT, cwd TEXT, title TEXT, preview TEXT, archived INTEGER, attached_thread_parent_id TEXT);",
            "CREATE TABLE thread_read_receipts (thread_id TEXT, first_unread_turn TEXT);"
        ])
        _ = try execSQL(".codex/sqlite/codex.db", [
            "CREATE TABLE local_thread_catalog (host_id TEXT, thread_id TEXT, display_title TEXT, cwd TEXT, conversation_origin TEXT, chatgpt_async_status INTEGER, source_updated_at REAL, missing_candidate INTEGER, thread_source TEXT);",
            "CREATE TABLE local_thread_catalog_hosts (host_id TEXT, host_kind TEXT);",
            "CREATE TABLE active_chat_turns (thread_id TEXT, observed_at_ms REAL);",
            "CREATE TABLE live_visualization_suggestions (thread_id TEXT, status TEXT);",
            "CREATE TABLE inbox_items (title TEXT, description TEXT, thread_id TEXT, created_at REAL, read_at REAL);",
            "CREATE TABLE automation_runs (thread_id TEXT, status TEXT, read_at REAL, thread_title TEXT, inbox_title TEXT, inbox_summary TEXT, updated_at REAL);",
            "INSERT INTO local_thread_catalog_hosts VALUES ('chatgpt:cloud', 'chatgpt');"
        ])

        let longPrompt = "我后面要出门 4 天，要保持这台电脑正常可用。你帮我检查一下目前这台电脑，看我 4 天不在家，它是否能正常工作、不出意外。"

        // 1. 新建云端对话尚未落盘，侧边栏标题为原始长 prompt 且处理中
        let pStep1 = CodexGPTProvider(
            homeDirectory: tempHome.path,
            assumeHostAliveForTesting: true,
            enableLiveAX: false,
            liveSidebarOverride: [
                longPrompt: LiveSidebarStatus(rawTitle: longPrompt, isWorking: true, isWaitingInput: false)
            ],
            allSidebarTitlesOverride: [longPrompt],
            activeWindowTitleOverride: longPrompt
        )
        let r1 = try XCTUnwrap(pStep1.collect(frontmostBundleId: "com.google.antigravity", preferences: AppPreferences.shared, includeIdleHistory: false))
        XCTAssertEqual(r1.count, 1)
        XCTAssertEqual(r1.first?.phase, .running)

        // 2. ChatGPT 自动把标题重命名为「检查电脑可用性」并落盘；旧长标题从侧边栏消失
        _ = try execSQL(".codex/sqlite/codex.db", [
            "INSERT INTO local_thread_catalog VALUES ('chatgpt:cloud', '6b117bfa-e320-83ea-83c7-d6bd8670fa23', '检查电脑可用性', NULL, 'tpp', 0, \(nowSec), 0, NULL);"
        ])
        let pStep2 = CodexGPTProvider(
            homeDirectory: tempHome.path,
            assumeHostAliveForTesting: true,
            enableLiveAX: false,
            liveSidebarOverride: [
                "检查电脑可用性": LiveSidebarStatus(rawTitle: "检查电脑可用性", isWorking: true, isWaitingInput: false)
            ],
            allSidebarTitlesOverride: ["检查电脑可用性"],
            activeWindowTitleOverride: "检查电脑可用性"
        )
        let r2 = try XCTUnwrap(pStep2.collect(frontmostBundleId: "com.google.antigravity", preferences: AppPreferences.shared, includeIdleHistory: false))
        XCTAssertEqual(r2.count, 1, "重命名后不应残留旧长标题的幽灵未读条目")
        XCTAssertEqual(r2.first?.rawId, "6b117bfa-e320-83ea-83c7-d6bd8670fa23")

        // 3. 若超过 60 字符的长标题确实以未读态停留在侧边栏，点击后通过截断后的 title 或 rawId 均可彻底清除
        CodexGPTProvider.resetTransientStateForTesting()
        let pLongRun = CodexGPTProvider(
            homeDirectory: tempHome.path,
            assumeHostAliveForTesting: true,
            enableLiveAX: false,
            liveSidebarOverride: [
                longPrompt: LiveSidebarStatus(rawTitle: longPrompt, isWorking: true, isWaitingInput: false)
            ],
            allSidebarTitlesOverride: [longPrompt],
            activeWindowTitleOverride: "其他对话"
        )
        _ = try XCTUnwrap(pLongRun.collect(frontmostBundleId: "com.google.antigravity", preferences: AppPreferences.shared, includeIdleHistory: false))

        let pLongDone = CodexGPTProvider(
            homeDirectory: tempHome.path,
            assumeHostAliveForTesting: true,
            enableLiveAX: false,
            liveSidebarOverride: [:],
            allSidebarTitlesOverride: [longPrompt],
            activeWindowTitleOverride: "其他对话"
        )
        let rDone = try XCTUnwrap(pLongDone.collect(frontmostBundleId: "com.google.antigravity", preferences: AppPreferences.shared, includeIdleHistory: false))
        let longUnreadItem = try XCTUnwrap(rDone.first(where: { $0.rawId.hasPrefix("live:") }))
        XCTAssertEqual(longUnreadItem.phase, .completedUnread)

        // 用截断后的 item.title（不传 rawId）也能成功清除
        CodexGPTProvider.markSessionViewed(title: longUnreadItem.title)
        let rCleared = try XCTUnwrap(pLongDone.collect(frontmostBundleId: "com.google.antigravity", preferences: AppPreferences.shared, includeIdleHistory: false))
        XCTAssertTrue(rCleared.filter { $0.rawId.hasPrefix("live:") }.isEmpty, "截断后的长标题也必须能清除 unseenCompleted 缓存")
    }

    // MARK: - 4. Grok Bot 黄金测试

    func testGrokBotGoldenFixtures() throws {
        let nowMs = Date().timeIntervalSince1970 * 1000.0
        let rosterKey = base32Lower("acct1.roster.last-roster") + ".blob"
        let replicaKey = base32Lower("acct1.transcript.replicas.bot-run") + ".blob"

        _ = try writeJSON("Library/Application Support/Grok Bot/sand-client-persistence/\(rosterKey)", [
            "value": [
                "rows": [
                    [
                        "id": "bot-run",
                        "name": "执行中的 Bot",
                        "lastActivityAt": nowMs,
                        "lastViewedAt": nowMs - 10_000,
                        "hasUnread": false
                    ],
                    [
                        "id": "bot-wait",
                        "name": "等待确认的 Bot",
                        "lastActivityAt": nowMs - 5_000,
                        "lastViewedAt": nowMs - 20_000,
                        "awaitingUserResponse": ["kind": "question"]
                    ]
                ]
            ]
        ])
        _ = try writeJSON("Library/Application Support/Grok Bot/sand-client-persistence/\(replicaKey)", [
            "value": [
                "entries": [
                    ["isStreaming": true, "timestampMs": nowMs, "role": "assistant", "content": "正在输出"]
                ]
            ]
        ])

        let provider = GrokBotProvider(homeDirectory: tempHome.path, enableLiveAX: false)
        let items = try XCTUnwrap(provider.collect(frontmostBundleId: nil, preferences: AppPreferences.shared, includeIdleHistory: true))
        let byId = Dictionary(uniqueKeysWithValues: items.map { ($0.rawId, $0) })

        XCTAssertEqual(byId["bot-run"]?.phase, .running)
        XCTAssertEqual(byId["bot-wait"]?.phase, .waitingInput)
    }

    // MARK: - 5. DeepSeek 黄金测试

    func testDeepSeekGoldenFixtures() throws {
        let nowMs = Date().timeIntervalSince1970 * 1000.0
        _ = try writeJSON(".dsh/storages/workspace.json", [
            "global": ["archivedSessionIds": ["ds-arch"]],
            "tables": ["workspaces": [:]]
        ])
        _ = try writeJSON(".dsh/storages/session_projcache/sessions/ds-run.json", [
            "record": [
                "rows": [
                    "title": ["val": "DeepSeek 运行中"],
                    "turnBoundary": ["val": ["openTurnStartSeq": 3]],
                    "timeContext": ["val": ["lastMessageTime": nowMs]]
                ]
            ]
        ])
        _ = try writeJSON(".dsh/storages/session_projcache/sessions/ds-wait.json", [
            "record": [
                "rows": [
                    "title": ["val": "DeepSeek 提问中"],
                    "userQuestions": ["val": ["questions": ["active": [["id": "q1"]]]]],
                    "timeContext": ["val": ["lastMessageTime": nowMs]]
                ]
            ]
        ])
        _ = try writeJSON(".dsh/storages/session_projcache/sessions/ds-arch.json", [
            "record": [
                "rows": [
                    "title": ["val": "已归档"],
                    "turnBoundary": ["val": ["openTurnStartSeq": 1]],
                    "timeContext": ["val": ["lastMessageTime": nowMs]]
                ]
            ]
        ])

        let provider = DeepSeekProvider(homeDirectory: tempHome.path)
        let items = try XCTUnwrap(provider.collect(frontmostBundleId: nil, preferences: AppPreferences.shared, includeIdleHistory: true))
        let byId = Dictionary(uniqueKeysWithValues: items.map { ($0.rawId, $0) })

        XCTAssertEqual(byId["ds-run"]?.phase, .running)
        XCTAssertEqual(byId["ds-wait"]?.phase, .waitingInput)
        XCTAssertNil(byId["ds-arch"])
    }

    // MARK: - 6. DateParser & StatFileCache

    func testDateParserAndStatFileCache() throws {
        let d1 = try XCTUnwrap(DateParser.parseTimestamp("2026-12-02 04:15:10.383667+00:00"))
        XCTAssertEqual(d1.timeIntervalSince1970, 1_796_184_910.383667, accuracy: 0.001)
        let d2 = try XCTUnwrap(DateParser.parseTimestamp("2026-12-02T12:15:10+08:00"))
        XCTAssertEqual(d2.timeIntervalSince1970, 1_796_184_910.0, accuracy: 0.001)

        let cache = StatFileCache<String>()
        let file = try writeText("cache-test.txt", "v1")
        var parseCalls = 0
        let first = cache.getOrParse(path: file) { parseCalls += 1; return try? String(contentsOfFile: file, encoding: .utf8) }
        let second = cache.getOrParse(path: file) { parseCalls += 1; return try? String(contentsOfFile: file, encoding: .utf8) }
        XCTAssertEqual(first, "v1")
        XCTAssertEqual(second, "v1")
        XCTAssertEqual(parseCalls, 1)

        // 改写文件内容触发 size/mtime 变化 -> 重新解析
        _ = try writeText("cache-test.txt", "v2-updated")
        let third = cache.getOrParse(path: file) { parseCalls += 1; return try? String(contentsOfFile: file, encoding: .utf8) }
        XCTAssertEqual(third, "v2-updated")
        XCTAssertEqual(parseCalls, 2)
    }

    // MARK: - 7. P2-2 SQLiteConnectionPool data_version 增量刷新验证

    func testSQLiteConnectionPoolDataVersionIncremental() throws {
        let dbPath = try execSQL("pool-test.sqlite", [
            "CREATE TABLE kv (k TEXT PRIMARY KEY, v TEXT);",
            "INSERT INTO kv VALUES ('state', 'v1');"
        ])
        let r1 = SQLiteReader.queryOptional(path: dbPath, sql: "SELECT v FROM kv WHERE k = 'state';")
        XCTAssertEqual(r1?.first?["v"]?.stringValue, "v1")
        let s1 = try XCTUnwrap(SQLiteConnectionPool.shared.versionStamp(of: dbPath))
        let s2 = try XCTUnwrap(SQLiteConnectionPool.shared.versionStamp(of: dbPath))
        XCTAssertEqual(s1.dataVersion, s2.dataVersion)

        // 外部连接写入 -> data_version 递增，常驻只读连接必须立即看到 v2（绝不读旧缓存）
        _ = try execSQL("pool-test.sqlite", ["UPDATE kv SET v = 'v2' WHERE k = 'state';"])
        let s3 = try XCTUnwrap(SQLiteConnectionPool.shared.versionStamp(of: dbPath))
        XCTAssertNotEqual(s1.dataVersion, s3.dataVersion)
        let r2 = SQLiteReader.queryOptional(path: dbPath, sql: "SELECT v FROM kv WHERE k = 'state';")
        XCTAssertEqual(r2?.first?["v"]?.stringValue, "v2")
    }

    // MARK: - 8. P2-3 异步并发采集协议验证

    func testSessionCollectorConcurrentAsync() async {
        let collector = SessionCollector()
        let cache = CollectorCache()
        let (_, diags) = await collector.collectAllAsync(
            frontmostBundleId: nil,
            preferences: AppPreferences.shared,
            includeIdleHistory: false,
            cache: cache,
            dirtyProviders: nil,
            timeoutMs: 2000
        )
        XCTAssertEqual(diags.count, 5)
    }

    // MARK: - 9. 一键已读水位线与新进度自动恢复

    func testMarkUnreadDismissedAndReappearOnProgressChange() throws {
        let suiteName = "com.sessionisland.tests.dismissed.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        func makeItem(
            key: String,
            provider: SessionProviderKind,
            phase: SessionPhase,
            updatedSec: TimeInterval,
            stepCount: Int? = nil,
            subtitle: String = "已完成"
        ) -> SessionItem {
            SessionItem(
                key: key,
                rawId: key,
                provider: provider,
                title: "会话 \(key)",
                subtitle: subtitle,
                phase: phase,
                updatedAt: Date(timeIntervalSince1970: updatedSec),
                lastUsedAt: Date(timeIntervalSince1970: updatedSec),
                lastUserInputAt: nil,
                workspacePath: nil,
                projectId: nil,
                hostId: nil,
                stepCount: stepCount,
                subagentCount: 0,
                isCurrentlyFocusedInClient: false,
                isAutomation: false,
                isMarkedUnread: phase == .completedUnread,
                deepLinkURL: nil,
                filterPageURL: nil,
                fallbackWebURL: nil,
                explain: "test"
            )
        }

        let store = ViewReceiptStore(userDefaults: defaults)
        let t0: TimeInterval = 1_800_000_000

        let agUnread = makeItem(key: "antigravity:a1", provider: .antigravity, phase: .completedUnread, updatedSec: t0, stepCount: 5, subtitle: "已完成第5步")
        let gptUnread = makeItem(key: "gpt:g1", provider: .gpt, phase: .completedUnread, updatedSec: t0, subtitle: "GPT回复")
        let agRunning = makeItem(key: "antigravity:a2", provider: .antigravity, phase: .running, updatedSec: t0, stepCount: 2, subtitle: "执行中")
        let agWaiting = makeItem(key: "antigravity:a3", provider: .antigravity, phase: .waitingInput, updatedSec: t0, stepCount: 3, subtitle: "等待确认")
        let grokLive = makeItem(key: "grokBot:live-bot1", provider: .grokBot, phase: .completedUnread, updatedSec: t0, subtitle: "旧预览")

        // 1. 仅一键已读「筛选出的」agUnread 与 grokLive（传入 running/waiting 也会被忽略，未筛选的 gptUnread 不受影响）
        store.markUnreadItemsDismissed([agUnread, agRunning, agWaiting, grokLive])

        let round1 = store.reconcileAndFilterDismissedUnread(
            items: [agUnread, gptUnread, agRunning, agWaiting, grokLive],
            refreshedProviders: [.antigravity, .gpt, .grokBot]
        )
        let byKey1 = Dictionary(uniqueKeysWithValues: round1.map { ($0.key, $0) })
        XCTAssertEqual(byKey1["antigravity:a1"]?.phase, .idleRead, "被一键已读的未读应转为 idleRead 从提醒列表消失")
        XCTAssertEqual(byKey1["grokBot:live-bot1"]?.phase, .idleRead, "合成时间戳条目被一键已读后应消失")
        XCTAssertEqual(byKey1["gpt:g1"]?.phase, .completedUnread, "未被筛选一键已读的其他平台未读必须保留")
        XCTAssertEqual(byKey1["antigravity:a2"]?.phase, .running, "进行中绝不被一键已读压制")
        XCTAssertEqual(byKey1["antigravity:a3"]?.phase, .waitingInput, "待处理绝不被一键已读压制")

        // 2. 合成时间戳条目即使 updatedAt 变成 Date()（+60s），只要摘要未变仍保持已读；摘要一变立刻恢复未读
        let grokLiveLaterSameSub = makeItem(key: "grokBot:live-bot1", provider: .grokBot, phase: .completedUnread, updatedSec: t0 + 60, subtitle: "旧预览")
        let round2 = store.reconcileAndFilterDismissedUnread(items: [grokLiveLaterSameSub], refreshedProviders: [.grokBot])
        XCTAssertEqual(round2.first?.phase, .idleRead)

        let grokLiveNewSub = makeItem(key: "grokBot:live-bot1", provider: .grokBot, phase: .completedUnread, updatedSec: t0 + 65, subtitle: "新进度摘要")
        let round3 = store.reconcileAndFilterDismissedUnread(items: [grokLiveNewSub], refreshedProviders: [.grokBot])
        XCTAssertEqual(round3.first?.phase, .completedUnread, "摘要变化应视为新进度并再次出现")

        // 3. 持久化后重启：flush + 新实例仍记住水位线
        store.flush()
        let reloadedStore = ViewReceiptStore(userDefaults: defaults)
        let round4 = reloadedStore.reconcileAndFilterDismissedUnread(items: [agUnread], refreshedProviders: [.antigravity])
        XCTAssertEqual(round4.first?.phase, .idleRead, "重启后无新进度的旧未读不应复活")

        // 4. 步数或时间推进 -> 立刻再次出现
        let agStepAdvanced = makeItem(key: "antigravity:a1", provider: .antigravity, phase: .completedUnread, updatedSec: t0, stepCount: 6, subtitle: "已完成第5步")
        let round5 = reloadedStore.reconcileAndFilterDismissedUnread(items: [agStepAdvanced], refreshedProviders: [.antigravity])
        XCTAssertEqual(round5.first?.phase, .completedUnread, "步数增加应视为新进度并再次出现")

        // 5. 再次一键已读后，若会话进入 running 再完成为 completedUnread（即使时间戳相同）也应再次出现
        reloadedStore.markUnreadItemsDismissed([agStepAdvanced])
        let agNowRunning = makeItem(key: "antigravity:a1", provider: .antigravity, phase: .running, updatedSec: t0, stepCount: 6, subtitle: "已完成第5步")
        let round6 = reloadedStore.reconcileAndFilterDismissedUnread(items: [agNowRunning], refreshedProviders: [.antigravity])
        XCTAssertEqual(round6.first?.phase, .running)

        let round7 = reloadedStore.reconcileAndFilterDismissedUnread(items: [agStepAdvanced], refreshedProviders: [.antigravity])
        XCTAssertEqual(round7.first?.phase, .completedUnread, "经历 running 后再次完成应重新出现")

        // 6. 原客户端自行标为已读（不再出现在 actionable 中）后，自动清理水位线；之后再出现同时间戳未读也正常显示
        reloadedStore.markUnreadItemsDismissed([agStepAdvanced])
        _ = reloadedStore.reconcileAndFilterDismissedUnread(items: [], refreshedProviders: [.antigravity])
        let round8 = reloadedStore.reconcileAndFilterDismissedUnread(items: [agStepAdvanced], refreshedProviders: [.antigravity])
        XCTAssertEqual(round8.first?.phase, .completedUnread, "原生已读清理水位线后再次未读应正常出现")

        // 7. 刚处于运行态（仍在 3.5s 瞬时切换防抖窗口内）的会话绝不允许被一键已读误隐藏
        let graceKey = "claude:local_grace_1"
        reloadedStore.recordRunningNow(key: graceKey)
        let transientUnread = makeItem(key: graceKey, provider: .claude, phase: .completedUnread, updatedSec: t0, subtitle: "工具切换间隙")
        reloadedStore.markUnreadItemsDismissed([transientUnread])
        XCTAssertTrue(reloadedStore.isWithinRunningGracePeriod(key: graceKey), "一键已读绝不能清除运行防抖期记录")
        let round9 = reloadedStore.reconcileAndFilterDismissedUnread(items: [transientUnread], refreshedProviders: [.claude])
        XCTAssertEqual(round9.first?.phase, .completedUnread, "运行防抖期内的会话绝不能写入一键已读压制水位线")
    }

    func testAntigravityBackgroundTaskStaysRunningAndNotHiddenByReadAll() throws {
        _ = try execSQL(".gemini/antigravity/conversation_summaries.db", [
            """
            CREATE TABLE conversation_summaries (
                conversation_id TEXT,
                parent_conversation_id TEXT,
                title TEXT,
                preview TEXT,
                step_count INTEGER,
                last_modified_time TEXT,
                workspace_uris TEXT,
                status TEXT,
                project_id TEXT,
                not_fully_idle INTEGER,
                last_user_input_time TEXT,
                killed INTEGER,
                nesting_depth INTEGER
            );
            """,
            "INSERT INTO conversation_summaries VALUES ('cid-bg-active', NULL, '后台编译中', '编译安装中', 20, '2026-12-16 01:57:30+00:00', '[]', 'CASCADE_RUN_STATUS_IDLE', 'proj-1', 0, '2026-12-16 01:54:52+00:00', 0, 0);",
            "INSERT INTO conversation_summaries VALUES ('cid-bg-done', NULL, '后台已完成', '编译完毕', 22, '2026-12-16 01:58:01+00:00', '[]', 'CASCADE_RUN_STATUS_IDLE', 'proj-1', 0, '2026-12-16 01:54:52+00:00', 0, 0);",
            "INSERT INTO conversation_summaries VALUES ('cid-bg-daemon', NULL, '常驻服务已完成', '已启动dev', 10, '2026-12-16 01:50:00+00:00', '[]', 'CASCADE_RUN_STATUS_IDLE', 'proj-1', 0, '2026-12-16 01:49:00+00:00', 0, 0);"
        ])

        _ = try writeText(".gemini/antigravity/annotations/cid-bg-active.pbtxt", "last_user_view_time: { seconds: 1700000000 }\n")
        _ = try writeText(".gemini/antigravity/brain/cid-bg-active/.system_generated/logs/transcript.jsonl", """
        {"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE"}
        {"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"run_command","args":{"CommandLine":"xcodebuild","WaitMsBeforeAsync":"10000"}}]}
        {"source":"MODEL","type":"GENERIC","status":"RUNNING","content":"Created At: 2026-12-16T09:57:20+08:00\\nTool is running as a background task with task id: cid-bg-active/task-10\\nTask Description: xcodebuild"}
        {"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"正在后台编译并安装，完成后立即通知你。"}
        {"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","content":"<SYSTEM_MESSAGE>\\n[Message] sender=cid-bg-active/task-10 content=Background command is still running\\n</SYSTEM_MESSAGE>"}
        """)

        _ = try writeText(".gemini/antigravity/annotations/cid-bg-done.pbtxt", "last_user_view_time: { seconds: 1700000000 }\n")
        _ = try writeText(".gemini/antigravity/brain/cid-bg-done/.system_generated/logs/transcript.jsonl", """
        {"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE"}
        {"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"run_command","args":{"CommandLine":"xcodebuild","WaitMsBeforeAsync":"10000"}}]}
        {"source":"MODEL","type":"GENERIC","status":"RUNNING","content":"Tool is running as a background task with task id: cid-bg-done/task-11"}
        {"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","content":"<SYSTEM_MESSAGE>\\n[Message] sender=cid-bg-done/task-11 content=Task id \\"cid-bg-done/task-11\\" finished with result:\\nCommand exited with code 0.\\n</SYSTEM_MESSAGE>"}
        {"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"已编译安装完成。"}
        """)

        _ = try writeText(".gemini/antigravity/annotations/cid-bg-daemon.pbtxt", "last_user_view_time: { seconds: 1700000000 }\n")
        _ = try writeText(".gemini/antigravity/brain/cid-bg-daemon/.system_generated/logs/transcript.jsonl", """
        {"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE"}
        {"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"run_command","args":{"CommandLine":"npm run dev","IsDaemon":"true"}}]}
        {"source":"MODEL","type":"GENERIC","status":"RUNNING","content":"Tool is running as a background task with task id: cid-bg-daemon/task-12"}
        {"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"本地服务已启动。"}
        """)

        let provider = AntigravityProvider(
            homeDirectory: tempHome.path,
            enableLiveAX: false,
            assumeHostAliveForTesting: true
        )
        let items = try XCTUnwrap(provider.collect(frontmostBundleId: nil, preferences: AppPreferences.shared, includeIdleHistory: false))
        let byId = Dictionary(uniqueKeysWithValues: items.map { ($0.rawId, $0) })

        XCTAssertEqual(byId["cid-bg-active"]?.phase, .running, "等待非守护后台任务完成期间必须保持 running，不能降级为未读")
        XCTAssertEqual(byId["cid-bg-done"]?.phase, .completedUnread, "后台任务已收到完成消息后应正常归为 completedUnread")
        XCTAssertEqual(byId["cid-bg-daemon"]?.phase, .completedUnread, "IsDaemon 常驻进程不应永久卡在 running")

        let suiteName = "com.sessionisland.tests.bgread.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = ViewReceiptStore(userDefaults: defaults)

        // 执行一键已读：后台编译中的会话保持 running 绝不隐藏，已完成未读会话正常转为 idleRead
        store.markUnreadItemsDismissed(items)
        let reconciled = store.reconcileAndFilterDismissedUnread(items: items, refreshedProviders: [.antigravity])
        let afterById = Dictionary(uniqueKeysWithValues: reconciled.map { ($0.rawId, $0) })
        XCTAssertEqual(afterById["cid-bg-active"]?.phase, .running, "一键已读后后台进行中会话必须保留显示")
        XCTAssertEqual(afterById["cid-bg-done"]?.phase, .idleRead, "一键已读后真正完成的未读会话应被标为已读")
    }

    func testClaudeClickReceiptClearsUnreadAndReappearsOnNewTurn() throws {
        let suiteName = "com.sessionisland.tests.claudeclick.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = ViewReceiptStore(userDefaults: defaults)

        let t0: TimeInterval = 1_800_000_000
        let unread = SessionItem(
            key: "claude:local_demo-1",
            rawId: "local_demo-1",
            provider: .claude,
            title: "当前已打开的未读会话",
            subtitle: "demo · 已完成",
            phase: .completedUnread,
            updatedAt: Date(timeIntervalSince1970: t0),
            lastUsedAt: Date(timeIntervalSince1970: t0),
            lastUserInputAt: nil,
            workspacePath: "/tmp/demo",
            projectId: nil,
            hostId: nil,
            stepCount: nil,
            subagentCount: 0,
            isCurrentlyFocusedInClient: false,
            isAutomation: false,
            isMarkedUnread: true,
            deepLinkURL: "claude://code/continue?session=local_demo-1&source=spotlight",
            filterPageURL: "claude://code/main-window?source=desktop_action",
            fallbackWebURL: nil,
            explain: "lastTurnEdgeAt>lastFocusedAt"
        )

        // 点击跳转后，即使 Claude 磁盘上的 lastFocusedAt 尚未刷新，未读状态立即消除
        store.markCardClicked(for: unread)
        let afterClick = store.reconcileAndFilterDismissedUnread(items: [unread], refreshedProviders: [.claude])
        XCTAssertEqual(afterClick.first?.phase, .idleRead)

        // 后续有新回复推进 updatedAt -> 自动恢复未读
        let newer = SessionItem(
            key: unread.key,
            rawId: unread.rawId,
            provider: .claude,
            title: unread.title,
            subtitle: "demo · 新回复",
            phase: .completedUnread,
            updatedAt: Date(timeIntervalSince1970: t0 + 30),
            lastUsedAt: Date(timeIntervalSince1970: t0 + 30),
            lastUserInputAt: nil,
            workspacePath: unread.workspacePath,
            projectId: nil,
            hostId: nil,
            stepCount: nil,
            subagentCount: 0,
            isCurrentlyFocusedInClient: false,
            isAutomation: false,
            isMarkedUnread: true,
            deepLinkURL: unread.deepLinkURL,
            filterPageURL: unread.filterPageURL,
            fallbackWebURL: nil,
            explain: unread.explain
        )
        let afterNewTurn = store.reconcileAndFilterDismissedUnread(items: [newer], refreshedProviders: [.claude])
        XCTAssertEqual(afterNewTurn.first?.phase, .completedUnread)
    }

    func testAntigravityCardClickDismissesUnreadUntilNextProgress() throws {
        let suiteName = "com.sessionisland.tests.agy.click.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = ViewReceiptStore(userDefaults: defaults)
        let t0: TimeInterval = 1_798_514_784
        let unread = SessionItem(
            key: "antigravity:agy-demo-1",
            rawId: "agy-demo-1",
            provider: .antigravity,
            title: "LINGO 项目正式日报执行",
            subtitle: "Lingo · 125 步",
            phase: .completedUnread,
            updatedAt: Date(timeIntervalSince1970: t0),
            lastUsedAt: Date(timeIntervalSince1970: t0),
            lastUserInputAt: nil,
            workspacePath: "/tmp/Lingo",
            projectId: nil,
            hostId: nil,
            stepCount: 125,
            subagentCount: 0,
            isCurrentlyFocusedInClient: false,
            isAutomation: false,
            isMarkedUnread: false,
            deepLinkURL: nil,
            filterPageURL: "antigravity://open",
            fallbackWebURL: nil,
            explain: "lastModified>lastView"
        )

        // 点击跳转成功（如 already_active）后，即使原 App 尚未写回 last_user_view_time，也立即消未读
        store.markCardClicked(for: unread)
        let afterClick = store.reconcileAndFilterDismissedUnread(items: [unread], refreshedProviders: [.antigravity])
        XCTAssertEqual(afterClick.first?.phase, .idleRead)

        // 一旦有新步数推进，自动清除水位线并恢复未读
        let progressed = SessionItem(
            key: unread.key,
            rawId: unread.rawId,
            provider: .antigravity,
            title: unread.title,
            subtitle: "Lingo · 126 步",
            phase: .completedUnread,
            updatedAt: Date(timeIntervalSince1970: t0 + 15),
            lastUsedAt: Date(timeIntervalSince1970: t0 + 15),
            lastUserInputAt: nil,
            workspacePath: unread.workspacePath,
            projectId: nil,
            hostId: nil,
            stepCount: 126,
            subagentCount: 0,
            isCurrentlyFocusedInClient: false,
            isAutomation: false,
            isMarkedUnread: false,
            deepLinkURL: nil,
            filterPageURL: unread.filterPageURL,
            fallbackWebURL: nil,
            explain: unread.explain
        )
        let afterProgress = store.reconcileAndFilterDismissedUnread(items: [progressed], refreshedProviders: [.antigravity])
        XCTAssertEqual(afterProgress.first?.phase, .completedUnread)
    }

    // MARK: - 10. 跨平台派发父子识别与树状归组

    func testDispatchLinkResolverAndTreeBuilder() throws {
        let cliSid = "526d14af-1009-4595-8f84-d4eee6bb8594"
        let agyCid1 = "13ae0a5b-10fa-49ed-b9b4-fe50544160d6"
        let agyCid2 = "4220f006-f477-4067-b876-9fe0dcf9e617"
        let agyCidExplicit = "f1ff3622-2b96-49e8-b42d-125eea940455"

        // 1. Claude jsonl 中包含 anti-watch 与 anti-mark-read 派发记录
        _ = try writeText(".claude/projects/-tmp-demo/\(cliSid).jsonl", """
        {"type":"assistant","content":"~/.claude/scripts/anti-watch.sh watch \(agyCid1)"}
        {"type":"assistant","content":"~/.claude/scripts/anti-mark-read.sh --wait \(agyCid2)"}
        """)

        // 2. 显式登记文件 dispatch-links.jsonl
        _ = try writeText("Library/Application Support/SessionIsland/dispatch-links.jsonl", """
        {"parentProvider":"claude","parentId":"local_claude-main","childProvider":"antigravity","childId":"\(agyCidExplicit)","createdAt":1800000100}
        """)

        let t0: TimeInterval = 1_800_000_000
        func makeItem(
            key: String,
            rawId: String,
            provider: SessionProviderKind,
            phase: SessionPhase,
            updatedOffset: TimeInterval,
            aliasIds: [String]? = nil
        ) -> SessionItem {
            SessionItem(
                key: key,
                rawId: rawId,
                provider: provider,
                title: "会话 \(rawId)",
                subtitle: "sub",
                phase: phase,
                updatedAt: Date(timeIntervalSince1970: t0 + updatedOffset),
                lastUsedAt: Date(timeIntervalSince1970: t0 + updatedOffset),
                lastUserInputAt: nil,
                workspacePath: nil,
                projectId: nil,
                hostId: nil,
                stepCount: nil,
                subagentCount: 0,
                isCurrentlyFocusedInClient: false,
                isAutomation: false,
                isMarkedUnread: phase == .completedUnread,
                deepLinkURL: nil,
                filterPageURL: nil,
                fallbackWebURL: nil,
                explain: "test",
                aliasIds: aliasIds
            )
        }

        let claudeParentIdle = makeItem(
            key: "claude:local_claude-main",
            rawId: "local_claude-main",
            provider: .claude,
            phase: .idleRead,
            updatedOffset: 10,
            aliasIds: [cliSid]
        )
        let agyRun1 = makeItem(
            key: "antigravity:\(agyCid1)",
            rawId: agyCid1,
            provider: .antigravity,
            phase: .running,
            updatedOffset: 50
        )
        let agyWait2 = makeItem(
            key: "antigravity:\(agyCid2)",
            rawId: agyCid2,
            provider: .antigravity,
            phase: .waitingInput,
            updatedOffset: 40
        )
        let agyExplicit = makeItem(
            key: "antigravity:\(agyCidExplicit)",
            rawId: agyCidExplicit,
            provider: .antigravity,
            phase: .completedUnread,
            updatedOffset: 30
        )
        let standalone = makeItem(
            key: "gpt:standalone-1",
            rawId: "standalone-1",
            provider: .gpt,
            phase: .completedUnread,
            updatedOffset: 60
        )

        let resolver = DispatchLinkResolver(homeDirectory: tempHome.path, snapshotTTL: 0)
        let linkedAll = resolver.applyParentLinks(
            to: [claudeParentIdle, agyRun1, agyWait2, agyExplicit, standalone],
            forceRefresh: true
        )
        let byKey = Dictionary(uniqueKeysWithValues: linkedAll.map { ($0.key, $0) })

        XCTAssertEqual(byKey["antigravity:\(agyCid1)"]?.parentKey, "claude:local_claude-main")
        XCTAssertEqual(byKey["antigravity:\(agyCid2)"]?.parentKey, "claude:local_claude-main")
        XCTAssertEqual(byKey["antigravity:\(agyCidExplicit)"]?.parentKey, "claude:local_claude-main")
        XCTAssertNil(byKey["gpt:standalone-1"]?.parentKey)

        // 模拟「全部提醒」Tab：默认子任务收起，claudeParentIdle 通过 contextPool 自动作为树根带出
        let actionableOnly = linkedAll.filter { $0.phase.isActionable }
        let collapsedDefault = SessionTreeBuilder.build(
            displayItems: actionableOnly,
            contextPool: linkedAll,
            enableHierarchy: true,
            sortByLastUsed: false,
            expandedParentKeys: []
        )
        XCTAssertEqual(collapsedDefault.count, 2)
        XCTAssertEqual(collapsedDefault[0].item.key, "claude:local_claude-main")
        XCTAssertTrue(collapsedDefault[0].isCollapsed)
        XCTAssertEqual(collapsedDefault[0].childCount, 3)
        XCTAssertEqual(collapsedDefault[0].activeChildCount, 2)
        XCTAssertTrue(collapsedDefault[0].isContextParent)
        XCTAssertEqual(collapsedDefault[1].item.key, "gpt:standalone-1")

        // 显式展开父节点：三个子节点紧随其后，按 waitingInput -> running -> completedUnread 排序
        let tree = SessionTreeBuilder.build(
            displayItems: actionableOnly,
            contextPool: linkedAll,
            enableHierarchy: true,
            sortByLastUsed: false,
            expandedParentKeys: ["claude:local_claude-main"]
        )

        XCTAssertEqual(tree.count, 5)
        XCTAssertEqual(tree[0].item.key, "claude:local_claude-main")
        XCTAssertEqual(tree[0].depth, 0)
        XCTAssertFalse(tree[0].isCollapsed)
        XCTAssertEqual(tree[0].childCount, 3)
        XCTAssertEqual(tree[0].activeChildCount, 2)
        XCTAssertTrue(tree[0].isContextParent)

        XCTAssertEqual(tree[1].item.key, "antigravity:\(agyCid2)")
        XCTAssertEqual(tree[1].depth, 1)
        XCTAssertFalse(tree[1].isLastChild)

        XCTAssertEqual(tree[2].item.key, "antigravity:\(agyCid1)")
        XCTAssertEqual(tree[2].depth, 1)
        XCTAssertFalse(tree[2].isLastChild)

        XCTAssertEqual(tree[3].item.key, "antigravity:\(agyCidExplicit)")
        XCTAssertEqual(tree[3].depth, 1)
        XCTAssertTrue(tree[3].isLastChild)

        XCTAssertEqual(tree[4].item.key, "gpt:standalone-1")
        XCTAssertEqual(tree[4].depth, 0)

        // 禁用层级（enableHierarchy == false）：自动退回平铺
        let flat = SessionTreeBuilder.build(
            displayItems: actionableOnly,
            contextPool: linkedAll,
            enableHierarchy: false,
            sortByLastUsed: false,
            expandedParentKeys: []
        )
        XCTAssertEqual(flat.count, actionableOnly.count)
        XCTAssertTrue(flat.allSatisfy { $0.depth == 0 })
    }

    // MARK: - 14. Codex「需要用户输入」与 Claude 侧栏副会话标题解析回归测试

    func testCodexWaitingUserInputTokens() {
        XCTAssertTrue(CodexGPTProvider.matchesWaitingToken("需要用户输入"))
        XCTAssertTrue(CodexGPTProvider.matchesWaitingToken("  需要用户输入  "))
        XCTAssertTrue(CodexGPTProvider.matchesWaitingToken("需要输入"))
        XCTAssertTrue(CodexGPTProvider.matchesWaitingToken("Needs input"))
        XCTAssertTrue(CodexGPTProvider.matchesWaitingToken("Needs user input"))
        XCTAssertTrue(CodexGPTProvider.matchesWaitingToken("Waiting for user input"))
        XCTAssertFalse(CodexGPTProvider.matchesWaitingToken("处理中"))
        XCTAssertFalse(CodexGPTProvider.matchesWaitingToken(""))
    }

    func testClaudeSidebarSpawnedTitleParsing() {
        let zhUnread = ClaudeProvider.parseSidebarLinkTitle(
            "[验收] 灵感分季、设置图标、相册入口 由 Claude 从 [验收] 筛选行上下滚修复与自由组合入口 发起 未读回复"
        )
        XCTAssertEqual(zhUnread.pureTitle, "[验收] 灵感分季、设置图标、相册入口")
        XCTAssertEqual(zhUnread.spawnedFromTitle, "[验收] 筛选行上下滚修复与自由组合入口")
        XCTAssertTrue(zhUnread.isUnread)
        XCTAssertFalse(zhUnread.isWaiting)
        XCTAssertFalse(zhUnread.isRunning)

        let zhPlain = ClaudeProvider.parseSidebarLinkTitle(
            "[修复中] 形象绑定与动效 由 Claude 从 [修复中] 设计师立体形象重做 + 构图线 发起"
        )
        XCTAssertEqual(zhPlain.pureTitle, "[修复中] 形象绑定与动效")
        XCTAssertEqual(zhPlain.spawnedFromTitle, "[修复中] 设计师立体形象重做 + 构图线")
        XCTAssertFalse(zhPlain.isUnread)

        let enWaiting = ClaudeProvider.parseSidebarLinkTitle(
            "Fix image upload Started by Claude from Main Refactor Needs your input"
        )
        XCTAssertEqual(enWaiting.pureTitle, "Fix image upload")
        XCTAssertEqual(enWaiting.spawnedFromTitle, "Main Refactor")
        XCTAssertTrue(enWaiting.isWaiting)

        let normal = ClaudeProvider.parseSidebarLinkTitle("普通主会话 未读回复")
        XCTAssertEqual(normal.pureTitle, "普通主会话")
        XCTAssertNil(normal.spawnedFromTitle)
        XCTAssertTrue(normal.isUnread)
    }

    // MARK: - 15. Claude 三态后台任务检测与 Codex exec 子任务/卡住检测

    func testClaudeBackgroundTasksDistinguishesThreeStates() throws {
        let acct = "11111111-2222-3333-4444-555555555555"
        let nowMs = Date().timeIntervalSince1970 * 1000.0
        _ = try writeJSON("Library/Application Support/Claude/config.json", [
            "lastKnownAccountUuid": acct
        ])

        let myPid = getpid()
        let bsd = ProcessFDScanner.bsdInfo(pid: myPid)
        let utcFmt = DateFormatter()
        utcFmt.locale = Locale(identifier: "en_US_POSIX")
        utcFmt.timeZone = TimeZone(secondsFromGMT: 0)
        utcFmt.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        let procStartStr = utcFmt.string(from: Date(timeIntervalSince1970: TimeInterval(bsd?.startSeconds ?? UInt64(Date().timeIntervalSince1970))))

        // 回合已结束（status = idle），但有未完成后台任务 bo2mrmu10（a3bc18b433803f5ed 已完成）
        _ = try writeJSON(".claude/sessions/\(myPid).json", [
            "pid": Int(myPid),
            "sessionId": "cli-bg-1",
            "hostSessionId": "local_bg-1",
            "cwd": "/tmp/demo",
            "status": "idle",
            "kind": "interactive",
            "entrypoint": "claude-desktop",
            "procStart": procStartStr,
            "name": "设计师立体形象重做",
            "updatedAt": nowMs
        ])
        _ = try writeJSON("Library/Application Support/Claude/claude-code-sessions/\(acct)/org1/local_bg-1.json", [
            "sessionId": "local_bg-1",
            "cliSessionId": "cli-bg-1",
            "title": "设计师立体形象重做",
            "cwd": "/tmp/demo",
            "isArchived": false,
            "lastActivityAt": nowMs - 10_000,
            "lastTurnEdgeAt": nowMs - 10_000,
            "lastFocusedAt": nowMs - 60_000
        ])

        let tmpTasksRoot = tempHome.appendingPathComponent("tmp-claude-tasks").path
        _ = try writeText("tmp-claude-tasks/-tmp-demo/cli-bg-1/tasks/bo2mrmu10.output", "")
        _ = try writeText("tmp-claude-tasks/-tmp-demo/cli-bg-1/tasks/a3bc18b433803f5ed.output", "")

        let jsonlRel = ".claude/projects/-tmp-demo/cli-bg-1.jsonl"
        let jsonlInitial = """
        {"type":"user","timestamp":"2026-12-27T16:18:57.374Z","toolUseResult":{"backgroundTaskId":"bo2mrmu10"}}
        {"type":"user","timestamp":"2026-12-27T16:18:58.000Z","message":{"role":"user","content":[{"type":"tool_result","content":[{"type":"text","text":"Async agent launched successfully.\\nagentId: a3bc18b433803f5ed"}]}]}}
        {"type":"queue-operation","operation":"enqueue","content":"<task-notification>\\n<task-id>a3bc18b433803f5ed</task-id>\\n<status>completed</status>\\n</task-notification>"}
        """
        _ = try writeText(jsonlRel, jsonlInitial)

        ViewReceiptStore.shared.clearRunning(key: "claude:local_bg-1")
        let provider = ClaudeProvider(
            homeDirectory: tempHome.path,
            enableLiveAX: false,
            assumeDesktopAppAliveForTesting: true,
            tmpTasksBaseDir: tmpTasksRoot
        )

        // 状态 2：回合已结束但 bo2mrmu10 仍在后台运行 -> running + 「后台进行中」，不能显示为完成
        let itemsBg = try XCTUnwrap(provider.collect(frontmostBundleId: nil, preferences: AppPreferences.shared, includeIdleHistory: true))
        let bgItem = itemsBg.first(where: { $0.rawId == "local_bg-1" })
        XCTAssertEqual(bgItem?.phase, .running)
        XCTAssertEqual(bgItem?.statusLabelOverride, "后台进行中")
        XCTAssertEqual(bgItem?.effectiveStatusLabel, "后台进行中")

        // 状态 3：当 bo2mrmu10 也收到 task-notification 后 -> 回到 completedUnread（不再是后台进行中）
        let jsonlDone = jsonlInitial + "\n" + """
        {"type":"queue-operation","operation":"enqueue","content":"<task-notification>\\n<task-id>bo2mrmu10</task-id>\\n<status>completed</status>\\n</task-notification>"}
        """
        _ = try writeText(jsonlRel, jsonlDone)
        ViewReceiptStore.shared.clearRunning(key: "claude:local_bg-1")

        let itemsDone = try XCTUnwrap(provider.collect(frontmostBundleId: nil, preferences: AppPreferences.shared, includeIdleHistory: true))
        let doneItem = itemsDone.first(where: { $0.rawId == "local_bg-1" })
        XCTAssertEqual(doneItem?.phase, .completedUnread)
        XCTAssertNil(doneItem?.statusLabelOverride)

        // 状态 4：后台任务通过 TaskStop 主动停止（不写 <task-notification>，且 .output 文件仍留存磁盘）-> 不应再显示「后台进行中」
        _ = try writeText("tmp-claude-tasks/-tmp-demo/cli-bg-1/tasks/btn9j91l3.output", "partial log\n")
        let jsonlStopped = jsonlDone + "\n" + """
        {"type":"user","timestamp":"2026-12-27T16:50:00.000Z","message":{"role":"user","content":[{"type":"tool_result","content":"Command running in background with ID: btn9j91l3."}]}}
        {"type":"user","timestamp":"2026-12-27T16:57:27.000Z","toolUseResult":{"message":"Successfully stopped task: btn9j91l3 (codex exec)","task_id":"btn9j91l3","task_type":"local_bash"}}
        """
        _ = try writeText(jsonlRel, jsonlStopped)
        ViewReceiptStore.shared.clearRunning(key: "claude:local_bg-1")

        let itemsStopped = try XCTUnwrap(provider.collect(frontmostBundleId: nil, preferences: AppPreferences.shared, includeIdleHistory: true))
        let stoppedItem = itemsStopped.first(where: { $0.rawId == "local_bg-1" })
        XCTAssertEqual(stoppedItem?.phase, .completedUnread)
        XCTAssertNil(stoppedItem?.statusLabelOverride)
    }

    func testCodexExecSubtasksParentLinkAndStuckDetection() throws {
        CodexGPTProvider.resetTransientStateForTesting()
        let nowSec = Date().timeIntervalSince1970

        // 1. 命令行识别：区分 codex exec 与 exec-server
        XCTAssertTrue(CodexGPTProvider.isCodexExecCommand(["/Applications/ChatGPT.app/.../codex", "exec", "-m", "gpt-6.3"]))
        XCTAssertTrue(CodexGPTProvider.isCodexExecCommand(["/usr/local/bin/codex", "-c", "foo=1", "exec", "resume", "01a2b81c-95b3-7391-8030-0f0a613cec78"]))
        XCTAssertFalse(CodexGPTProvider.isCodexExecCommand(["/Applications/ChatGPT.app/.../codex", "-c", "a=1", "exec-server", "--config"]))

        // 2. 准备 state_5.sqlite + Claude 注册表 + 两个模拟 codex exec 进程（一个正常运行，一个卡在 stdin 40 分钟）
        let activeTid = "01a2b84c-4c8d-7031-b682-0b4b10ffa44d"
        let activeRollout = try writeText(".codex/sessions/2026/12/28/rollout-2026-12-28T00-18-57-\(activeTid).jsonl", "{\"type\":\"event_msg\"}\n")
        _ = try execSQL(".codex/state_5.sqlite", [
            "CREATE TABLE threads (id TEXT, rollout_path TEXT, updated_at REAL, source TEXT, cwd TEXT, title TEXT, preview TEXT, archived INTEGER, attached_thread_parent_id TEXT);",
            "CREATE TABLE thread_read_receipts (thread_id TEXT, first_unread_turn TEXT);",
            "INSERT INTO threads VALUES ('\(activeTid)', '\(activeRollout)', \(nowSec), 'exec', '/tmp/site', '# 第 1 轮任务书：素体', '', 0, NULL);"
        ])
        _ = try execSQL(".codex/sqlite/codex.db", [
            "CREATE TABLE local_thread_catalog (host_id TEXT, thread_id TEXT, display_title TEXT, cwd TEXT, conversation_origin TEXT, chatgpt_async_status INTEGER, source_updated_at REAL, missing_candidate INTEGER, thread_source TEXT);",
            "CREATE TABLE local_thread_catalog_hosts (host_id TEXT, host_kind TEXT);",
            "CREATE TABLE active_chat_turns (thread_id TEXT, observed_at_ms REAL);",
            "CREATE TABLE live_visualization_suggestions (thread_id TEXT, status TEXT);",
            "CREATE TABLE inbox_items (title TEXT, description TEXT, thread_id TEXT, created_at REAL, read_at REAL);",
            "CREATE TABLE automation_runs (thread_id TEXT, status TEXT, read_at REAL, thread_title TEXT, inbox_title TEXT, inbox_summary TEXT, updated_at REAL);"
        ])
        _ = try writeJSON(".claude/sessions/78527.json", [
            "pid": 78527,
            "sessionId": "cli-parent-1",
            "hostSessionId": "local_parent-1"
        ])

        let mockProcs: [LiveExecProcessSnapshot] = [
            // 正在干活的 codex exec（有子进程、CPU 1.5s、有刚更新的 rollout）
            LiveExecProcessSnapshot(
                pid: 25497,
                args: ["/usr/local/bin/codex", "exec", "-C", "/tmp/site"],
                startSeconds: nowSec - 120,
                cpuSeconds: 1.5,
                hasChildren: true,
                openRolloutPath: activeRollout,
                ancestorPids: [25483, 78527]
            ),
            // 卡在等待标准输入 40 分钟的 codex exec（无子进程、CPU 0.1s、无 rollout）
            LiveExecProcessSnapshot(
                pid: 29999,
                args: ["/usr/local/bin/codex", "exec", "-C", "/tmp/site"],
                startSeconds: nowSec - 2400,
                cpuSeconds: 0.1,
                hasChildren: false,
                openRolloutPath: nil,
                ancestorPids: [29990, 78527]
            )
        ]

        let provider = CodexGPTProvider(
            homeDirectory: tempHome.path,
            assumeHostAliveForTesting: true,
            enableLiveAX: false,
            liveExecProcessesOverride: mockProcs
        )
        let items = try XCTUnwrap(provider.collect(frontmostBundleId: nil, preferences: AppPreferences.shared, includeIdleHistory: true))
        let byKey = Dictionary(uniqueKeysWithValues: items.map { ($0.key, $0) })

        let runningExec = byKey["gpt:exec:\(activeTid)"]
        XCTAssertEqual(runningExec?.phase, .running)
        XCTAssertNil(runningExec?.statusLabelOverride)
        XCTAssertEqual(runningExec?.parentKey, "claude:local_parent-1")
        XCTAssertEqual(runningExec?.title, "# 第 1 轮任务书：素体")

        let stuckExec = byKey["gpt:exec:exec-pid-29999"]
        XCTAssertEqual(stuckExec?.phase, .waitingInput)
        XCTAssertEqual(stuckExec?.statusLabelOverride, "可能卡住")
        XCTAssertEqual(stuckExec?.effectiveStatusLabel, "可能卡住")
        XCTAssertEqual(stuckExec?.parentKey, "claude:local_parent-1")
    }

    func testCodexExecCwdParentFallbackAndContextHydration() throws {
        CodexGPTProvider.resetTransientStateForTesting()
        let nowSec = Date().timeIntervalSince1970
        let nowMs = nowSec * 1000.0
        let acct = "11111111-2222-3333-4444-555555555555"

        _ = try writeJSON("Library/Application Support/Claude/config.json", [
            "lastKnownAccountUuid": acct
        ])

        let irisRoot = tempHome.appendingPathComponent("Desktop/iris").path
        let irisSub = tempHome.appendingPathComponent("Desktop/iris/iris-ui-redesign").path
        let medeoSibling = tempHome.appendingPathComponent("Desktop/medeo-fe-os-cleanup-b").path
        let medeoRoot = tempHome.appendingPathComponent("Desktop/medeo-fe").path
        try FileManager.default.createDirectory(atPath: irisSub, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: medeoSibling, withIntermediateDirectories: true)

        _ = try execSQL(".codex/state_5.sqlite", [
            "CREATE TABLE threads (id TEXT, rollout_path TEXT, updated_at REAL, source TEXT, cwd TEXT, title TEXT, preview TEXT, archived INTEGER, attached_thread_parent_id TEXT);",
            "CREATE TABLE thread_read_receipts (thread_id TEXT, first_unread_turn TEXT);"
        ])
        _ = try execSQL(".codex/sqlite/codex.db", [
            "CREATE TABLE local_thread_catalog (host_id TEXT, thread_id TEXT, display_title TEXT, cwd TEXT, conversation_origin TEXT, chatgpt_async_status INTEGER, source_updated_at REAL, missing_candidate INTEGER, thread_source TEXT);",
            "CREATE TABLE local_thread_catalog_hosts (host_id TEXT, host_kind TEXT);",
            "CREATE TABLE active_chat_turns (thread_id TEXT, observed_at_ms REAL);",
            "CREATE TABLE live_visualization_suggestions (thread_id TEXT, status TEXT);",
            "CREATE TABLE inbox_items (title TEXT, description TEXT, thread_id TEXT, created_at REAL, read_at REAL);",
            "CREATE TABLE automation_runs (thread_id TEXT, status TEXT, read_at REAL, thread_title TEXT, inbox_title TEXT, inbox_summary TEXT, updated_at REAL);"
        ])

        // 活跃 Claude 主会话（cwd = Desktop/iris，idle 状态）
        _ = try writeJSON(".claude/sessions/37690.json", [
            "pid": 37690,
            "sessionId": "cli-iris",
            "hostSessionId": "local_iris-main",
            "cwd": irisRoot,
            "kind": "interactive",
            "status": "idle",
            "updatedAt": nowMs
        ])
        // 同名兄弟前缀的 Claude 主会话（cwd = Desktop/medeo-fe），绝不能误吞 Desktop/medeo-fe-os-cleanup-b
        _ = try writeJSON(".claude/sessions/81604.json", [
            "pid": 81604,
            "sessionId": "cli-medeo",
            "hostSessionId": "local_medeo-main",
            "cwd": medeoRoot,
            "kind": "interactive",
            "status": "busy",
            "updatedAt": nowMs
        ])
        // 另一个位于通用目录 Desktop 的会话，绝不能吞掉无关子项目
        let desktopDir = tempHome.appendingPathComponent("Desktop").path
        _ = try writeJSON(".claude/sessions/90001.json", [
            "pid": 90001,
            "sessionId": "cli-desktop",
            "hostSessionId": "local_desktop-generic",
            "cwd": desktopDir,
            "kind": "interactive",
            "status": "busy",
            "updatedAt": nowMs
        ])
        // 对应的桌面记录（idleRead）用于验证 loadContextParentItems 补齐
        _ = try writeJSON("Library/Application Support/Claude/claude-code-sessions/\(acct)/org1/local_iris-main.json", [
            "sessionId": "local_iris-main",
            "cliSessionId": "cli-iris",
            "title": "设计 iris 全新 UI 风格",
            "cwd": irisRoot,
            "isArchived": false,
            "lastActivityAt": nowMs - 60_000,
            "lastFocusedAt": nowMs - 10_000
        ])

        // 1. 脱离进程树（ancestorPids = [68851, 1]）的 codex exec，应通过 cwd 子目录匹配归属到 local_iris-main
        // 2. 兄弟前缀目录 medeo-fe-os-cleanup-b 的 codex exec，不能误归到 medeo-fe 或 Desktop
        // 3. 无 -C、无 openRolloutPath、脱离进程树的 codex exec resume（带多组 -m/-i/-o 选项），应通过 processCwd 兜底归属并提取 resume UUID
        let resumeTid = "01a2bfa0-e3c6-74b3-a812-6af66062a170"
        let resumeArgs = [
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            "exec", "resume",
            "-m", "gpt-6.3-astra",
            "--effort", "high",
            "--skip-git-repo-check",
            "-i", "\(irisSub)/hand-geometry/draft.png",
            "-i", "/tmp/ref1.jpg",
            "-o", "tasks/motion-3.last.md",
            resumeTid, "-"
        ]
        XCTAssertEqual(CodexGPTProvider.extractResumeThreadId(from: resumeArgs), resumeTid)

        let mockProcs: [LiveExecProcessSnapshot] = [
            LiveExecProcessSnapshot(
                pid: 68860,
                args: ["/usr/local/bin/codex", "exec", "-C", irisSub],
                startSeconds: nowSec - 60,
                cpuSeconds: 4.2,
                hasChildren: true,
                openRolloutPath: nil,
                ancestorPids: [68851, 1]
            ),
            LiveExecProcessSnapshot(
                pid: 68861,
                args: ["/usr/local/bin/codex", "exec", "-C", medeoSibling],
                startSeconds: nowSec - 60,
                cpuSeconds: 2.1,
                hasChildren: true,
                openRolloutPath: nil,
                ancestorPids: [1]
            ),
            LiveExecProcessSnapshot(
                pid: 31675,
                args: resumeArgs,
                startSeconds: nowSec - 90,
                cpuSeconds: 2.6,
                hasChildren: true,
                openRolloutPath: nil,
                ancestorPids: [1],
                processCwd: irisSub
            )
        ]

        let codexProvider = CodexGPTProvider(
            homeDirectory: tempHome.path,
            assumeHostAliveForTesting: true,
            enableLiveAX: false,
            liveExecProcessesOverride: mockProcs
        )
        let items = try XCTUnwrap(codexProvider.collect(frontmostBundleId: nil, preferences: AppPreferences.shared, includeIdleHistory: false))
        let byKey = Dictionary(uniqueKeysWithValues: items.map { ($0.key, $0) })

        XCTAssertEqual(byKey["gpt:exec:exec-pid-68860"]?.parentKey, "claude:local_iris-main")
        XCTAssertTrue(byKey["gpt:exec:exec-pid-68860"]?.explain?.contains("parent=cwd") ?? false)
        XCTAssertNil(byKey["gpt:exec:exec-pid-68861"]?.parentKey)
        XCTAssertEqual(byKey["gpt:exec:\(resumeTid)"]?.parentKey, "claude:local_iris-main")
        XCTAssertEqual(byKey["gpt:exec:\(resumeTid)"]?.workspacePath, irisSub)
        XCTAssertTrue(byKey["gpt:exec:\(resumeTid)"]?.explain?.contains("parent=cwd") ?? false)

        // 验证同目录下优先选择 busy 会话、其次最新 updatedAt
        let sameDirPick = CodexGPTProvider.matchExecParentKeyByCwd(
            execCwd: irisSub,
            candidates: [
                .init(pid: 10, key: "claude:local_old-idle", cwd: irisRoot, status: "idle", updatedAtSec: 100),
                .init(pid: 11, key: "claude:local_new-idle", cwd: irisRoot, status: "idle", updatedAtSec: 200),
                .init(pid: 12, key: "claude:local_busy", cwd: irisRoot, status: "busy", updatedAtSec: 50)
            ],
            homeDirectory: tempHome.path
        )
        XCTAssertEqual(sameDirPick, "claude:local_busy")

        // 验证 ClaudeProvider.loadContextParentItems 可补回空闲主会话并被树状归组带出
        let claudeProvider = ClaudeProvider(
            homeDirectory: tempHome.path,
            enableLiveAX: false,
            assumeDesktopAppAliveForTesting: true
        )
        let hydratedParents = claudeProvider.loadContextParentItems(forIds: ["local_iris-main"])
        XCTAssertEqual(hydratedParents.count, 1)
        XCTAssertEqual(hydratedParents.first?.key, "claude:local_iris-main")
        XCTAssertEqual(hydratedParents.first?.phase, .idleRead)
        XCTAssertEqual(hydratedParents.first?.deepLinkURL, "claude://code/continue?session=local_iris-main&source=spotlight")

        let execItem = try XCTUnwrap(byKey["gpt:exec:exec-pid-68860"])
        let tree = SessionTreeBuilder.build(
            displayItems: [execItem],
            contextPool: [execItem] + hydratedParents,
            enableHierarchy: true,
            sortByLastUsed: false,
            expandedParentKeys: ["claude:local_iris-main"]
        )
        XCTAssertEqual(tree.count, 2)
        XCTAssertEqual(tree[0].item.key, "claude:local_iris-main")
        XCTAssertTrue(tree[0].isContextParent)
        XCTAssertEqual(tree[1].item.key, "gpt:exec:exec-pid-68860")
        XCTAssertEqual(tree[1].depth, 1)
    }

    func testExecJumpTargetResolutionPriority() {
        let now = Date()
        let parentItem = SessionItem(
            key: "claude:local_iris-main",
            rawId: "local_iris-main",
            provider: .claude,
            title: "设计 iris 全新 UI 风格",
            subtitle: "iris",
            phase: .idleRead,
            updatedAt: now,
            lastUsedAt: now,
            lastUserInputAt: nil,
            workspacePath: "/tmp/iris",
            projectId: nil,
            hostId: nil,
            stepCount: nil,
            subagentCount: 0,
            isCurrentlyFocusedInClient: false,
            isAutomation: false,
            isMarkedUnread: false,
            deepLinkURL: "claude://code/continue?session=local_iris-main&source=spotlight",
            filterPageURL: nil,
            fallbackWebURL: nil
        )
        let execWithParent = SessionItem(
            key: "gpt:exec:01a2",
            rawId: "01a2",
            provider: .gpt,
            title: "Codex 子任务 · iris-ui-redesign",
            subtitle: "iris-ui-redesign · codex exec",
            phase: .running,
            updatedAt: now,
            lastUsedAt: now,
            lastUserInputAt: nil,
            workspacePath: tempHome.path,
            projectId: nil,
            hostId: "exec",
            stepCount: nil,
            subagentCount: 0,
            isCurrentlyFocusedInClient: false,
            isAutomation: false,
            isMarkedUnread: false,
            deepLinkURL: nil,
            filterPageURL: nil,
            fallbackWebURL: nil,
            hostPid: 68860,
            parentKey: "claude:local_iris-main"
        )
        // 1. 有 parentItem -> 跳父会话
        XCTAssertEqual(
            SessionNavigator.resolveExecJumpTarget(item: execWithParent, parentItem: parentItem, hostAppAvailable: true),
            .parentSession(parentItem)
        )
        // 2. 缺失 parentItem 但有 claude:local_ parentKey -> 构造 Claude deepLink 兜底
        XCTAssertEqual(
            SessionNavigator.resolveExecJumpTarget(item: execWithParent, parentItem: nil, hostAppAvailable: true),
            .parentDeepLink(
                URL(string: "claude://code/continue?session=local_iris-main&source=spotlight")!,
                bundleId: SessionProviderKind.claude.bundleIdentifier
            )
        )
        // 3. 无父会话但有宿主终端 -> 跳宿主终端
        let execNoParent = SessionItem(
            key: "gpt:exec:01a3",
            rawId: "01a3",
            provider: .gpt,
            title: "Codex 子任务",
            subtitle: "codex exec",
            phase: .running,
            updatedAt: now,
            lastUsedAt: now,
            lastUserInputAt: nil,
            workspacePath: tempHome.path,
            projectId: nil,
            hostId: "exec",
            stepCount: nil,
            subagentCount: 0,
            isCurrentlyFocusedInClient: false,
            isAutomation: false,
            isMarkedUnread: false,
            deepLinkURL: nil,
            filterPageURL: nil,
            fallbackWebURL: nil,
            hostPid: 68860,
            parentKey: nil
        )
        XCTAssertEqual(
            SessionNavigator.resolveExecJumpTarget(item: execNoParent, parentItem: nil, hostAppAvailable: true),
            .hostTerminal(pid: 68860)
        )
        // 4. 无父会话且无宿主终端 -> 打开工作目录
        XCTAssertEqual(
            SessionNavigator.resolveExecJumpTarget(item: execNoParent, parentItem: nil, hostAppAvailable: false),
            .workspaceDirectory(URL(fileURLWithPath: tempHome.path, isDirectory: true))
        )
        // 5. 全无 -> .none（绝不回退到 ChatGPT 侧栏）
        let execEmpty = SessionItem(
            key: "gpt:exec:01a4",
            rawId: "01a4",
            provider: .gpt,
            title: "Codex 子任务",
            subtitle: "codex exec",
            phase: .running,
            updatedAt: now,
            lastUsedAt: now,
            lastUserInputAt: nil,
            workspacePath: "/nonexistent/path/for/session-island-test",
            projectId: nil,
            hostId: "exec",
            stepCount: nil,
            subagentCount: 0,
            isCurrentlyFocusedInClient: false,
            isAutomation: false,
            isMarkedUnread: false,
            deepLinkURL: nil,
            filterPageURL: nil,
            fallbackWebURL: nil,
            hostPid: nil,
            parentKey: nil
        )
        XCTAssertEqual(
            SessionNavigator.resolveExecJumpTarget(item: execEmpty, parentItem: nil, hostAppAvailable: false),
            .none
        )
    }

    func testUnifiedCrossProviderDispatchLinksAndMultiLevelTree() throws {
        let nowSec = Date().timeIntervalSince1970
        let claudeCliId = "11111111-1111-4111-8111-111111111111"
        let gptParentId = "22222222-2222-4222-8222-222222222222"
        let agyChildId = "33333333-3333-4333-8333-333333333333"
        let agyParentId = "44444444-4444-4444-8444-444444444444"
        let gptChildId = "55555555-5555-4555-8555-555555555555"

        // 1. Claude -> GPT (codex exec resume + `$C exec resume` 带长参数) + shell 变量前置写法（C=<uuid>; ... anti-watch.sh watch $C）+ JSON conversationId
        let agyVarId = "66666666-6666-4666-8666-666666666666"
        let agyJsonId = "77777777-7777-4777-8777-777777777777"
        let gptLongResumeId = "88888888-8888-4888-8888-888888888888"
        let unrelatedNextLineId = "99999999-9999-4999-8999-999999999999"
        _ = try writeText(".claude/projects/-tmp-demo/\(claudeCliId).jsonl", """
        {"type":"assistant","content":"codex exec resume \(gptParentId) -m gpt-6.3"}
        {"type":"assistant","content":"nohup $C exec resume -m gpt-6.3-astra --effort high --skip-git-repo-check -i /Users/demo/Desktop/iris/iris-ui-redesign/directions/S/hand-geometry/draft.png -i /private/tmp/ref1-ref2.jpg -i /private/tmp/ref3.jpg -o tasks/motion-3.last.md \(gptLongResumeId) - < tasks/motion-3.prompt.md"}
        {"type":"assistant","content":"unrelated line \(unrelatedNextLineId)"}
        {"type":"assistant","content":"D=~/Desktop/iris; C=\(agyVarId); for i in 1 2; do ~/.claude/scripts/anti-watch.sh watch $C; done"}
        {"type":"user","content":"\\"conversationId\\": \\"\(agyJsonId)\\""}
        """)
        // 2. GPT -> Antigravity (Codex rollout 日志里调用 anti-dispatch.sh / Created conversation)
        _ = try writeText(".codex/sessions/2026/12/28/rollout-2026-12-28T23-00-00-\(gptParentId).jsonl", """
        {"type":"event_msg","payload":{"text":"anti-dispatch.sh send \(agyChildId) 请修复 UI"}}
        """)
        // 3. Antigravity -> GPT (Antigravity transcript 日志里调用 codex exec resume)
        //    同时包含同端调试日志中顺带打印的 anti-watch.sh，绝不能误抢 Claude/GPT 对 Antigravity 子任务的父权
        _ = try writeText(".gemini/antigravity/brain/\(agyParentId)/.system_generated/logs/transcript.jsonl", """
        {"type":"assistant","text":"codex exec resume \(gptChildId) --skip-git-repo-check"}
        {"type":"tool_result","text":"C=\(agyVarId); ~/.claude/scripts/anti-watch.sh watch $C"}
        """)

        // 4. 准备 SQLite 供 CodexGPTProvider / AntigravityProvider 的 loadContextParentItems 补齐空闲父节点
        _ = try execSQL(".codex/state_5.sqlite", [
            "CREATE TABLE threads (id TEXT, rollout_path TEXT, updated_at REAL, source TEXT, cwd TEXT, title TEXT, preview TEXT, archived INTEGER, attached_thread_parent_id TEXT);",
            "INSERT INTO threads VALUES ('\(gptParentId)', '', \(nowSec), 'local', '/tmp/proj', 'GPT 主控会话', '', 0, NULL);"
        ])
        _ = try execSQL(".codex/sqlite/codex.db", [
            "CREATE TABLE local_thread_catalog (host_id TEXT, thread_id TEXT, display_title TEXT, cwd TEXT, conversation_origin TEXT, chatgpt_async_status INTEGER, source_updated_at REAL, missing_candidate INTEGER, thread_source TEXT);",
            "CREATE TABLE local_thread_catalog_hosts (host_id TEXT, host_kind TEXT);"
        ])
        _ = try execSQL(".gemini/antigravity/conversation_summaries.db", [
            "CREATE TABLE conversation_summaries (conversation_id TEXT, parent_conversation_id TEXT, title TEXT, preview TEXT, step_count INTEGER, last_modified_time TEXT, workspace_uris TEXT, status TEXT, project_id TEXT, not_fully_idle INTEGER, last_user_input_time TEXT, killed INTEGER, nesting_depth INTEGER);",
            "INSERT INTO conversation_summaries VALUES ('\(agyParentId)', NULL, 'AGY 主控会话', '', 3, '2026-12-28T15:00:00Z', '[\"file:///tmp/proj\"]', 'CASCADE_RUN_STATUS_IDLE', 'proj-1', 0, NULL, 0, 0);"
        ])

        let resolver = DispatchLinkResolver(homeDirectory: tempHome.path, snapshotTTL: 0)
        let links = resolver.resolveAllLinks(forceRefresh: true)
        XCTAssertEqual(links["gpt:\(gptParentId)"]?.provider, .claude)
        XCTAssertEqual(links["gpt:\(gptParentId)"]?.parentId, claudeCliId)
        XCTAssertEqual(links["gpt:\(gptLongResumeId)"]?.provider, .claude)
        XCTAssertEqual(links["gpt:\(gptLongResumeId)"]?.parentId, claudeCliId)
        XCTAssertNil(links["gpt:\(unrelatedNextLineId)"])
        XCTAssertEqual(links["antigravity:\(agyVarId)"]?.provider, .claude)
        XCTAssertEqual(links["antigravity:\(agyVarId)"]?.parentId, claudeCliId)
        XCTAssertEqual(links["antigravity:\(agyJsonId)"]?.provider, .claude)
        XCTAssertEqual(links["antigravity:\(agyJsonId)"]?.parentId, claudeCliId)
        XCTAssertEqual(links["antigravity:\(agyChildId)"]?.provider, .gpt)
        XCTAssertEqual(links["antigravity:\(agyChildId)"]?.parentId, gptParentId)
        XCTAssertEqual(links["gpt:\(gptChildId)"]?.provider, .antigravity)
        XCTAssertEqual(links["gpt:\(gptChildId)"]?.parentId, agyParentId)

        // 验证 CodexGPTProvider 与 AntigravityProvider 均支持空闲父节点上下文补齐
        let codexProvider = CodexGPTProvider(homeDirectory: tempHome.path, assumeHostAliveForTesting: true, enableLiveAX: false)
        let gptParents = codexProvider.loadContextParentItems(forIds: [gptParentId])
        XCTAssertEqual(gptParents.first?.key, "gpt:\(gptParentId)")
        XCTAssertEqual(gptParents.first?.title, "GPT 主控会话")
        XCTAssertEqual(gptParents.first?.deepLinkURL, "codex://threads/\(gptParentId)")

        let agyProvider = AntigravityProvider(homeDirectory: tempHome.path, enableLiveAX: false, assumeHostAliveForTesting: true)
        let agyParents = agyProvider.loadContextParentItems(forIds: [agyParentId])
        XCTAssertEqual(agyParents.first?.key, "antigravity:\(agyParentId)")
        XCTAssertEqual(agyParents.first?.title, "AGY 主控会话")

        // 验证 Claude -> GPT -> Antigravity 三级树归组与逐层展开
        let t0 = Date()
        let claudeRoot = SessionItem(
            key: "claude:local_root",
            rawId: "local_root",
            provider: .claude,
            title: "Claude 总控",
            subtitle: "proj",
            phase: .idleRead,
            updatedAt: t0,
            lastUsedAt: t0,
            lastUserInputAt: nil,
            workspacePath: "/tmp/proj",
            projectId: nil,
            hostId: nil,
            stepCount: nil,
            subagentCount: 0,
            isCurrentlyFocusedInClient: false,
            isAutomation: false,
            isMarkedUnread: false,
            deepLinkURL: nil,
            filterPageURL: nil,
            fallbackWebURL: nil,
            aliasIds: [claudeCliId]
        )
        let agyLeaf = SessionItem(
            key: "antigravity:\(agyChildId)",
            rawId: agyChildId,
            provider: .antigravity,
            title: "AGY 执行子任务",
            subtitle: "proj",
            phase: .running,
            updatedAt: t0.addingTimeInterval(30),
            lastUsedAt: t0.addingTimeInterval(30),
            lastUserInputAt: nil,
            workspacePath: "/tmp/proj",
            projectId: nil,
            hostId: nil,
            stepCount: nil,
            subagentCount: 0,
            isCurrentlyFocusedInClient: false,
            isAutomation: false,
            isMarkedUnread: false,
            deepLinkURL: nil,
            filterPageURL: nil,
            fallbackWebURL: nil
        )
        let gptMid = try XCTUnwrap(gptParents.first)
        let linked = resolver.applyParentLinks(to: [claudeRoot, gptMid, agyLeaf], forceRefresh: true)
        let linkedByKey = Dictionary(uniqueKeysWithValues: linked.map { ($0.key, $0) })
        XCTAssertEqual(linkedByKey["gpt:\(gptParentId)"]?.parentKey, "claude:local_root")
        XCTAssertEqual(linkedByKey["antigravity:\(agyChildId)"]?.parentKey, "gpt:\(gptParentId)")

        let expandedAll = SessionTreeBuilder.build(
            displayItems: [try XCTUnwrap(linkedByKey["antigravity:\(agyChildId)"])],
            contextPool: linked,
            enableHierarchy: true,
            sortByLastUsed: false,
            expandedParentKeys: ["claude:local_root", "gpt:\(gptParentId)"]
        )
        XCTAssertEqual(expandedAll.map(\.item.key), [
            "claude:local_root",
            "gpt:\(gptParentId)",
            "antigravity:\(agyChildId)"
        ])
        XCTAssertEqual(expandedAll.map(\.depth), [0, 1, 2])
        XCTAssertTrue(expandedAll[0].isContextParent)
        XCTAssertTrue(expandedAll[1].isContextParent)
        XCTAssertFalse(expandedAll[2].isContextParent)
        XCTAssertEqual(expandedAll[0].activeChildCount, 1)
        XCTAssertEqual(expandedAll[1].activeChildCount, 1)

        // 验证 fallbackParentDeepLink 也支持 gpt:<uuid>
        let gptFallback = SessionNavigator.fallbackParentDeepLink(for: "gpt:\(gptParentId)")
        XCTAssertEqual(gptFallback?.url.absoluteString, "codex://threads/\(gptParentId)")
        XCTAssertEqual(gptFallback?.bundleId, SessionProviderKind.gpt.bundleIdentifier)
    }

    func testAntigravityLocalizedAXAndPickerMatching() {
        // 1. 弹窗容器识别：含 Antigravity 2.43+ 的 AXApplicationDialog
        XCTAssertTrue(SessionNavigator.isAntigravityDialogContainer(role: "AXGroup", subrole: "AXApplicationDialog"))
        XCTAssertTrue(SessionNavigator.isAntigravityDialogContainer(role: "AXGroup", subrole: "AXDialog"))
        XCTAssertTrue(SessionNavigator.isAntigravityDialogContainer(role: "AXSheet", subrole: ""))
        XCTAssertFalse(SessionNavigator.isAntigravityDialogContainer(role: "AXGroup", subrole: "AXApplicationGroup"))

        // 2. 搜索框识别：区分真正的搜索框与无 placeholder 的范围筛选下拉框（val='对话'）
        XCTAssertTrue(SessionNavigator.isAntigravityPickerSearchInput(role: "AXComboBox", placeholder: "搜索对话…"))
        XCTAssertTrue(SessionNavigator.isAntigravityPickerSearchInput(role: "AXTextField", placeholder: "Search conversations..."))
        XCTAssertFalse(SessionNavigator.isAntigravityPickerSearchInput(role: "AXComboBox", placeholder: ""))
        XCTAssertFalse(SessionNavigator.isAntigravityPickerSearchInput(role: "AXStaticText", placeholder: "搜索对话…"))

        // 3. 侧栏 Landmark 识别：支持中文「边栏」并排除「面包屑导航」
        let zhSidebar = SessionNavigator.isAntigravitySidebarLandmark(subrole: "AXLandmarkNavigation", description: "边栏", title: "")
        XCTAssertTrue(zhSidebar.preferred)
        XCTAssertFalse(zhSidebar.fallback)

        let zhBreadcrumb = SessionNavigator.isAntigravitySidebarLandmark(subrole: "AXLandmarkNavigation", description: "面包屑导航", title: "")
        XCTAssertFalse(zhBreadcrumb.preferred)
        XCTAssertFalse(zhBreadcrumb.fallback)

        // 4. 弹窗 AXList 结果项标题匹配：支持纯标题子节点全等及合并值完整前缀匹配
        XCTAssertTrue(SessionNavigator.matchesAntigravityPickerResult(
            normalizedTarget: "执行小红书日常减法工作流",
            candidateTexts: ["执行小红书日常减法工作流", "jianfa-xhs-daily", "4h"],
            combinedValue: "执行小红书日常减法工作流 jianfa-xhs-daily 4h"
        ))
        XCTAssertTrue(SessionNavigator.matchesAntigravityPickerResult(
            normalizedTarget: "anti creativity filter bug",
            candidateTexts: [],
            combinedValue: "Anti Creativity Filter Bug session 管理 2m"
        ))
        XCTAssertFalse(SessionNavigator.matchesAntigravityPickerResult(
            normalizedTarget: "执行小红书",
            candidateTexts: ["执行小红书日常减法工作流"],
            combinedValue: "执行小红书日常减法工作流 jianfa-xhs-daily 4h"
        ))
    }

    func testNestedCodexExecParentLinkingByPidAndStrictSubdirCwd() throws {
        let fm = FileManager.default
        let tempHome = fm.temporaryDirectory.appendingPathComponent("sessionisland-nested-exec-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tempHome) }
        try fm.createDirectory(at: tempHome.appendingPathComponent(".codex"), withIntermediateDirectories: true)

        let now = Date().timeIntervalSince1970
        let parentAId = "01a2cc12-80ff-7783-98bf-874c720b4891"
        let parentBId = "01a2cb1e-9060-7e90-a675-a4920ba3e890"
        let sharedDir = "/Volumes/AI-Storage/Projects/iris-ui-redesign/directions/S"

        let procs: [LiveExecProcessSnapshot] = [
            // 兄弟父 codex exec A（同目录，PPID=1）
            LiveExecProcessSnapshot(
                pid: 79618,
                args: ["codex", "exec", "resume", parentAId],
                startSeconds: now - 300,
                cpuSeconds: 3.7,
                hasChildren: true,
                openRolloutPath: nil,
                ancestorPids: [1],
                processCwd: sharedDir
            ),
            // 兄弟父 codex exec B（同目录，PPID=1，不能与 A 互认父子）
            LiveExecProcessSnapshot(
                pid: 79615,
                args: ["codex", "exec", "resume", parentBId],
                startSeconds: now - 290,
                cpuSeconds: 3.8,
                hasChildren: true,
                openRolloutPath: nil,
                ancestorPids: [1],
                processCwd: sharedDir
            ),
            // 场景 1：嵌套子 codex exec（通过祖先 PID 25190 -> 79618 归属到父 A）
            LiveExecProcessSnapshot(
                pid: 25210,
                args: ["codex", "exec", "-m", "gpt-6-astra"],
                startSeconds: now - 60,
                cpuSeconds: 1.9,
                hasChildren: true,
                openRolloutPath: nil,
                ancestorPids: [25190, 79618],
                processCwd: "\(sharedDir)/outputs/lumi-e/visual-hn1n3nf3"
            ),
            // 场景 2：脱离进程树（PPID=1）的嵌套子 codex exec，通过严格子目录归属到父 exec
            LiveExecProcessSnapshot(
                pid: 25299,
                args: ["codex", "exec", "-m", "gpt-6-astra"],
                startSeconds: now - 40,
                cpuSeconds: 1.2,
                hasChildren: false,
                openRolloutPath: nil,
                ancestorPids: [1],
                processCwd: "\(sharedDir)/lumi-ip/sheets/reviews/e1/3af133a84d86"
            )
        ]

        let provider = CodexGPTProvider(
            homeDirectory: tempHome.path,
            assumeHostAliveForTesting: true,
            enableLiveAX: false,
            liveExecProcessesOverride: procs
        )
        let collected = try XCTUnwrap(provider.collect(frontmostBundleId: nil, preferences: AppPreferences.shared, includeIdleHistory: false))
        let byKey = Dictionary(uniqueKeysWithValues: collected.map { ($0.key, $0) })

        let itemA = try XCTUnwrap(byKey["gpt:exec:\(parentAId)"])
        let itemB = try XCTUnwrap(byKey["gpt:exec:\(parentBId)"])
        let childByPid = try XCTUnwrap(byKey["gpt:exec:exec-pid-25210"])
        let childBySubdir = try XCTUnwrap(byKey["gpt:exec:exec-pid-25299"])

        // 同目录兄弟绝不互相认作父子
        XCTAssertNil(itemA.parentKey)
        XCTAssertNil(itemB.parentKey)

        // 祖先 PID 精准归属到父 codex exec A
        XCTAssertEqual(childByPid.parentKey, itemA.key)
        XCTAssertTrue((childByPid.explain ?? "").contains("parent=exec_pid"))

        // 脱离进程树的严格子目录兜底归属到父 codex exec
        XCTAssertTrue(childBySubdir.parentKey == itemA.key || childBySubdir.parentKey == itemB.key)
        XCTAssertTrue((childBySubdir.explain ?? "").contains("parent=exec_cwd"))
    }

    func testDispatchLinkResolverCapturesFreshCodexExecSessionIdBanner() throws {
        let fm = FileManager.default
        let tempHome = fm.temporaryDirectory.appendingPathComponent("sessionisland-codex-banner-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tempHome) }

        let claudeProj = tempHome.appendingPathComponent(".claude/projects/-Users-test-proj")
        try fm.createDirectory(at: claudeProj, withIntermediateDirectories: true)

        let claudeCliId = "2eb5db68-3a3c-4335-9cc7-ee0d18409bc9"
        let freshCodexId = "01a2ccf9-5c8a-76b0-9637-ad91ba7658ba"
        let logLine = """
        {"type":"user","toolUseResult":{"stdout":"E3 已重新启动，进程号 86293\\nmodel: gpt-6.3-astra\\nreasoning effort: max\\nsession id: \(freshCodexId)\\n在运行"}}
        """
        try logLine.write(
            to: claudeProj.appendingPathComponent("\(claudeCliId).jsonl"),
            atomically: true,
            encoding: .utf8
        )

        let resolver = DispatchLinkResolver(homeDirectory: tempHome.path, snapshotTTL: 0)
        let links = resolver.resolveAllLinks(forceRefresh: true)
        let ref = try XCTUnwrap(links["gpt:\(freshCodexId)"])
        XCTAssertEqual(ref.provider, .claude)
        XCTAssertEqual(ref.parentId, claudeCliId)
    }
}
