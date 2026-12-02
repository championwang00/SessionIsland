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

        // 桌面记录 3: lastTurnEdgeAt > lastFocusedAt -> completedUnread
        _ = try writeJSON("Library/Application Support/Claude/claude-code-sessions/\(acct)/org1/local_unread-1.json", [
            "sessionId": "local_unread-1",
            "cliSessionId": "cli-unread-1",
            "title": "已完成的未读任务",
            "cwd": "/tmp/demo",
            "isArchived": false,
            "lastActivityAt": nowMs - 30_000,
            "lastTurnEdgeAt": nowMs - 30_000,
            "lastFocusedAt": nowMs - 60_000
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
        XCTAssertEqual(byId["local_hook-wait"]?.deepLinkURL, "claude://code/needs-input?session=local_hook-wait&source=spotlight")
        XCTAssertEqual(byId["local_unread-1"]?.phase, .completedUnread)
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
            "INSERT INTO local_thread_catalog VALUES ('chatgpt:cloud', 'cloud-async-1', '云端异步任务', NULL, 'cloud', 3, \(nowSec), 0, NULL);"
        ])

        let providerAlive = CodexGPTProvider(homeDirectory: tempHome.path, assumeHostAliveForTesting: true)
        let aliveItems = try XCTUnwrap(providerAlive.collect(frontmostBundleId: nil, preferences: AppPreferences.shared, includeIdleHistory: true))
        let aliveById = Dictionary(uniqueKeysWithValues: aliveItems.map { ($0.rawId, $0) })
        XCTAssertEqual(aliveById["th-open"]?.phase, .running)
        XCTAssertEqual(aliveById["th-done"]?.phase, .idleRead)
        XCTAssertEqual(aliveById["cloud-async-1"]?.phase, .running)
        XCTAssertEqual(aliveById["cloud-async-1"]?.explain?.contains("chatgpt_async_status=3"), true)

        // 宿主退出后，不再误判 running（A3）
        ViewReceiptStore.shared.clearRunning(key: "gpt:th-open")
        let providerDead = CodexGPTProvider(homeDirectory: tempHome.path, assumeHostAliveForTesting: false)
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
}
