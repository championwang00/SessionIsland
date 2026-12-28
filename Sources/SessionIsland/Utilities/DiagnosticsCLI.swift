import AppKit
import Foundation

/// 诊断与门禁 CLI（只读）：
/// - `--probe-locks`：验证 libproc 零抢锁探测
/// - `--selftest-dates`：验证手写时间戳解析
/// - `--calibrate-claude`：P1-5 输出 Claude 三源原始字段与推断 phase
/// - `--jump-stats`：P2-4 汇总 metrics/jumps.jsonl 跳转命中率
/// - `--selftest`：P2-4 五端一致性自检（不一致即非 0 退出）
enum DiagnosticsCLI {
    /// 返回 true 表示已处理该命令（进程应直接退出）
    static func handle(_ args: [String]) -> Bool {
        if args.contains("--probe-locks") {
            probeLocks()
            return true
        }
        if args.contains("--selftest-dates") {
            exit(selftestDates() ? 0 : 1)
        }
        if args.contains("--calibrate-claude") {
            print(ClaudeProvider().calibrateReport())
            return true
        }
        if args.contains("--jump-stats") {
            printJumpStats()
            return true
        }
        if args.contains("--selftest") {
            exit(runFiveProviderSelftest() ? 0 : 1)
        }
        if args.contains("--check-geometry") {
            exit(checkGeometryR3() ? 0 : 1)
        }
        return false
    }

    private static func probeLocks() {
        let home = NSHomeDirectory()
        let t0 = Date()
        let ag = ProcessFDScanner.openFiles(
            bundleIdentifier: SessionProviderKind.antigravity.bundleIdentifier,
            fallbackAppPath: SessionProviderKind.antigravity.appPath,
            underDirectory: (home as NSString).appendingPathComponent(".gemini/antigravity/presence"),
            suffix: ".lock"
        )
        let t1 = Date()
        let ds = ProcessFDScanner.openFiles(
            bundleIdentifier: SessionProviderKind.deepseek.bundleIdentifier,
            fallbackAppPath: SessionProviderKind.deepseek.appPath,
            underDirectory: (home as NSString).appendingPathComponent(".dsh/sessions"),
            suffix: "/session.lock"
        )
        let t2 = Date()
        print("Antigravity presence locks (\(ag.count), \(Int(t1.timeIntervalSince(t0) * 1000))ms):")
        ag.sorted().forEach { print("  \($0)") }
        print("DeepSeek session locks (\(ds.count), \(Int(t2.timeIntervalSince(t1) * 1000))ms):")
        ds.sorted().forEach { print("  \($0)") }
    }

    private static func selftestDates() -> Bool {
        let cases: [(String, Double)] = [
            ("2026-12-02 04:15:10.383667+00:00", 1_796_184_910.383667),
            ("2026-12-02T04:15:10Z", 1_796_184_910),
            ("2026-12-02T12:15:10+08:00", 1_796_184_910),
            ("2026-12-02T04:15:10.5Z", 1_796_184_910.5),
            ("2026-12-02 04:15:10", 1_796_184_910),
            ("2024-02-29T00:00:00Z", 1_709_164_800),
        ]
        var ok = true
        for (s, expected) in cases {
            let got = DateParser.parseTimestamp(s)?.timeIntervalSince1970 ?? -1
            let pass = abs(got - expected) < 0.001
            ok = ok && pass
            print("\(pass ? "PASS" : "FAIL") \(s) -> \(got) (expected \(expected))")
        }
        return ok
    }

    // MARK: - --jump-stats

    private static func printJumpStats() {
        let url = JumpMetricsLogger.fileURL
        print("=== SessionIsland --jump-stats ===")
        print("log: \(url.path)")
        guard let content = try? String(contentsOf: url, encoding: .utf8), !content.isEmpty else {
            print("(no jump records yet)")
            return
        }
        let decoder = JSONDecoder()
        var records: [JumpMetricsLogger.Record] = []
        for line in content.split(separator: "\n", omittingEmptySubsequences: true) {
            if let data = line.data(using: .utf8),
               let rec = try? decoder.decode(JumpMetricsLogger.Record.self, from: data) {
                records.append(rec)
            }
        }
        if records.isEmpty {
            print("(no valid jump records)")
            return
        }
        let grouped = Dictionary(grouping: records, by: { $0.provider })
        for provider in grouped.keys.sorted() {
            let list = grouped[provider] ?? []
            let total = list.count
            let okCount = list.filter { $0.success }.count
            let verifiedCount = list.filter { $0.verified }.count
            let avgMs = list.map { $0.durationMs }.reduce(0, +) / max(1, total)
            let rate = String(format: "%.1f%%", Double(okCount) * 100.0 / Double(total))
            let vRate = String(format: "%.1f%%", Double(verifiedCount) * 100.0 / Double(total))
            var extra = ""
            if provider == SessionProviderKind.antigravity.rawValue {
                let noPicker = list.filter { !$0.stage.hasPrefix("picker_") }.count
                extra = String(format: " | noPicker=%.1f%%", Double(noPicker) * 100.0 / Double(total))
            }
            print("  \(provider.padding(toLength: 12, withPad: " ", startingAt: 0)) total=\(total) success=\(okCount)(\(rate)) verified=\(verifiedCount)(\(vRate)) avgMs=\(avgMs)\(extra)")
        }
    }

    // MARK: - --selftest（五端一致性自检）

    private static func runFiveProviderSelftest() -> Bool {
        print("=== SessionIsland --selftest (5 providers) ===")
        let items = SessionMonitor.dumpSessionsSync()
        let byProvider = Dictionary(grouping: items, by: { $0.provider })
        var mismatches: [String] = []
        let home = NSHomeDirectory()

        // 1. Claude：对照 ~/.claude/sessions 存活注册表
        let claudeProvider = ClaudeProvider(homeDirectory: home)
        let reg = claudeProvider.loadRegistry()
        let claudeIsland = Dictionary(uniqueKeysWithValues: (byProvider[.claude] ?? []).map { ($0.rawId, $0) })
        var regKeys = Set<String>()
        for entry in reg {
            let k = entry.hostSessionId ?? entry.sessionId
            regKeys.insert(k)
            let got = claudeIsland[k]?.phase
            if entry.status == "busy" && got != .running && got != .waitingInput {
                mismatches.append("claude \(k): registry=busy but island=\(got?.rawValue ?? "none")")
            } else if entry.status == "waiting" && got != .waitingInput {
                mismatches.append("claude \(k): registry=waiting but island=\(got?.rawValue ?? "none")")
            } else if entry.status == "idle" && got == .running && claudeIsland[k]?.statusLabelOverride != "后台进行中" {
                mismatches.append("claude \(k): registry=idle but island=running")
            }
        }
        for it in (byProvider[.claude] ?? []) {
            if it.title.contains("[Request interrupted by user]") {
                mismatches.append("claude \(it.rawId): interrupted text leaked into title")
            }
        }
        print("  [claude     ] registry=\(reg.count) islandActionable=\((byProvider[.claude] ?? []).count)")

        // 2. Antigravity：对照 conversation_summaries.db + annotations
        let agyDb = (home as NSString).appendingPathComponent(".gemini/antigravity/conversation_summaries.db")
        let agyAnnDir = (home as NSString).appendingPathComponent(".gemini/antigravity/annotations")
        let agyIsland = Dictionary(uniqueKeysWithValues: (byProvider[.antigravity] ?? []).map { ($0.rawId, $0) })
        var agyChecked = 0
        if FileManager.default.fileExists(atPath: agyDb),
           let rows = SQLiteReader.queryOptional(
               path: agyDb,
               sql: """
               SELECT conversation_id, status, not_fully_idle, last_modified_time
               FROM conversation_summaries
               WHERE killed = 0 AND nesting_depth = 0
               ORDER BY last_modified_time DESC LIMIT 100;
               """
           ) {
            for row in rows {
                guard let cid = row["conversation_id"]?.stringValue, !cid.isEmpty else { continue }
                let annPath = (agyAnnDir as NSString).appendingPathComponent("\(cid).pbtxt")
                let annContent = (try? String(contentsOfFile: annPath, encoding: .utf8)) ?? ""
                if annContent.contains("archived:true") || annContent.contains("archived: true") { continue }
                agyChecked += 1
                let st = row["status"]?.stringValue ?? ""
                let nfi = row["not_fully_idle"]?.boolValue ?? false
                let running = (st == "CASCADE_RUN_STATUS_RUNNING" || st == "CASCADE_RUN_STATUS_BUSY" || st == "CASCADE_RUN_STATUS_CANCELING" || nfi)
                let got = agyIsland[cid]?.phase
                if running && got != .running && got != .waitingInput {
                    mismatches.append("antigravity \(cid): db running(\(st)/nfi=\(nfi)) but island=\(got?.rawValue ?? "none")")
                }
            }
        }
        print("  [antigravity] dbChecked=\(agyChecked) islandActionable=\((byProvider[.antigravity] ?? []).count)")

        // 3. Codex/GPT：对照 active_chat_turns + local_thread_catalog.chatgpt_async_status + automation_runs
        let codexDb = (home as NSString).appendingPathComponent(".codex/sqlite/codex.db")
        let codexStateDb = (home as NSString).appendingPathComponent(".codex/state_5.sqlite")
        let codexHostAlive = !NSRunningApplication.runningApplications(withBundleIdentifier: SessionProviderKind.gpt.bundleIdentifier)
            .filter({ !$0.isTerminated }).isEmpty
            || !ProcessFDScanner.pids(named: ["codex", "codex-cli"]).isEmpty
        let codexIsland = Dictionary(uniqueKeysWithValues: (byProvider[.gpt] ?? []).map { ($0.rawId, $0) })

        var hiddenCodexIds = Set<String>()
        if FileManager.default.fileExists(atPath: codexStateDb),
           let hRows = SQLiteReader.queryOptional(
               path: codexStateDb,
               sql: """
               SELECT id FROM threads
               WHERE archived != 0
                  OR attached_thread_parent_id IS NOT NULL
                  OR source LIKE '{"subagent":%'
                  OR source = 'exec';
               """
           ) {
            for r in hRows {
                if let id = r["id"]?.stringValue, !id.isEmpty { hiddenCodexIds.insert(id) }
            }
        }

        var activeTurnsCount = 0
        var cloudRunningCount = 0
        var autoRunningCount = 0
        if FileManager.default.fileExists(atPath: codexDb) {
            if codexHostAlive,
               let rows = SQLiteReader.queryOptional(path: codexDb, sql: "SELECT thread_id FROM active_chat_turns;") {
                for row in rows {
                    guard let tid = row["thread_id"]?.stringValue, !tid.isEmpty, !hiddenCodexIds.contains(tid) else { continue }
                    activeTurnsCount += 1
                    let got = codexIsland[tid]?.phase
                    if got != .running && got != .waitingInput {
                        mismatches.append("gpt \(tid): active_chat_turns present (host alive) but island=\(got?.rawValue ?? "none")")
                    }
                }
            }
            if let cloudRows = SQLiteReader.queryOptional(
                path: codexDb,
                sql: """
                SELECT thread_id, chatgpt_async_status
                FROM local_thread_catalog
                WHERE missing_candidate = 0
                  AND chatgpt_async_status IS NOT NULL
                  AND chatgpt_async_status != 0
                  AND (thread_source IS NULL OR (thread_source NOT LIKE '{"subagent":%' AND thread_source != 'exec'));
                """
            ) {
                for row in cloudRows {
                    guard let tid = row["thread_id"]?.stringValue, !tid.isEmpty, !hiddenCodexIds.contains(tid) else { continue }
                    cloudRunningCount += 1
                    let st = row["chatgpt_async_status"]?.intValue ?? 0
                    let got = codexIsland[tid]?.phase
                    if got != .running && got != .waitingInput {
                        mismatches.append("gpt \(tid): chatgpt_async_status=\(st) but island=\(got?.rawValue ?? "none")")
                    }
                }
            }
            if let autoRows = SQLiteReader.queryOptional(
                path: codexDb,
                sql: "SELECT thread_id, status FROM automation_runs ORDER BY updated_at DESC LIMIT 20;"
            ) {
                for row in autoRows {
                    guard let tid = row["thread_id"]?.stringValue, !tid.isEmpty, !hiddenCodexIds.contains(tid) else { continue }
                    let st = (row["status"]?.stringValue ?? "").uppercased()
                    if st.contains("RUNNING") || st.contains("PROGRESS") || st.contains("PENDING") {
                        autoRunningCount += 1
                        let got = codexIsland[tid]?.phase
                        if got != .running && got != .waitingInput {
                            mismatches.append("gpt \(tid): automation_runs status=\(st) but island=\(got?.rawValue ?? "none")")
                        }
                    }
                }
            }
        }
        print("  [gpt        ] hostAlive=\(codexHostAlive) activeTurns=\(activeTurnsCount) cloudRunning=\(cloudRunningCount) autoRunning=\(autoRunningCount) islandActionable=\((byProvider[.gpt] ?? []).count)")

        // 全端 explain 完整性校验：所有 actionable 条目均须提供非空判定依据
        for it in items where (it.explain ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            mismatches.append("\(it.provider.rawValue) \(it.rawId): missing explain")
        }

        // 4. Grok Bot：检查基础采集可用且无崩溃
        let grokCount = (byProvider[.grokBot] ?? []).count
        print("  [grokBot    ] islandActionable=\(grokCount)")

        // 5. DeepSeek：对照 session_projcache 中未归档的 openTurn / activeQuestions / plan
        let dshDir = (home as NSString).appendingPathComponent(".dsh")
        let wsPath = (dshDir as NSString).appendingPathComponent("storages/workspace.json")
        let projDir = (dshDir as NSString).appendingPathComponent("storages/session_projcache/sessions")
        var archivedDs = Set<String>()
        if let d = try? Data(contentsOf: URL(fileURLWithPath: wsPath)),
           let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
           let g = j["global"] as? [String: Any],
           let arr = g["archivedSessionIds"] as? [String] {
            archivedDs = Set(arr)
        }
        let dsIsland = Dictionary(uniqueKeysWithValues: (byProvider[.deepseek] ?? []).map { ($0.rawId, $0) })
        var dsChecked = 0
        if let files = try? FileManager.default.contentsOfDirectory(atPath: projDir) {
            for fn in files where fn.hasSuffix(".json") {
                let sid = String(fn.dropLast(5))
                if archivedDs.contains(sid) { continue }
                let full = (projDir as NSString).appendingPathComponent(fn)
                guard let d = try? Data(contentsOf: URL(fileURLWithPath: full)),
                      let root = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                      let rec = root["record"] as? [String: Any],
                      let rows = rec["rows"] as? [String: Any] else { continue }
                if (((rows["sessionListMetadata"] as? [String: Any])?["val"] as? [String: Any])?["blank"] as? Bool) == true {
                    continue
                }
                dsChecked += 1
                let turnVal = (rows["turnBoundary"] as? [String: Any])?["val"] as? [String: Any]
                let openTurn = turnVal?["openTurnStartSeq"] != nil && !(turnVal?["openTurnStartSeq"] is NSNull)
                let planVal = (rows["plan"] as? [String: Any])?["val"] as? [String: Any]
                let planRun = planVal?["running"] != nil && !(planVal?["running"] is NSNull)
                let planWant = planVal?["wanted"] != nil && !(planVal?["wanted"] is NSNull)
                let qs = ((((rows["userQuestions"] as? [String: Any])?["val"] as? [String: Any])?["questions"] as? [String: Any])?["active"] as? [Any]) ?? []
                let got = dsIsland[sid]?.phase
                if (!qs.isEmpty || planWant) && got != .waitingInput {
                    mismatches.append("deepseek \(sid): waiting in projcache but island=\(got?.rawValue ?? "none")")
                } else if (openTurn || planRun) && got != .running && got != .waitingInput {
                    mismatches.append("deepseek \(sid): running in projcache but island=\(got?.rawValue ?? "none")")
                }
            }
        }
        print("  [deepseek   ] checked=\(dsChecked) islandActionable=\((byProvider[.deepseek] ?? []).count)")

        if mismatches.isEmpty {
            print("SELFTEST PASS (0 mismatches)")
            return true
        } else {
            print("SELFTEST FAIL (\(mismatches.count) mismatches):")
            for m in mismatches {
                print("  - \(m)")
            }
            return false
        }
    }

    // MARK: - R3 几何零像素误差自检（CGWindowListCopyWindowInfo vs stageSize）

    private static func checkGeometryR3() -> Bool {
        print("=== SessionIsland --check-geometry (R3) ===")
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        let snapURL = appSupport.appendingPathComponent("SessionIsland/geometry_status.json")
        guard let data = try? Data(contentsOf: snapURL),
              let snap = try? JSONDecoder().decode(IslandGeometrySnapshot.self, from: data) else {
            print("FAIL: missing or invalid \(snapURL.path)")
            return false
        }

        let options: CGWindowListOption = [.optionOnScreenOnly]
        guard let infoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            print("FAIL: CGWindowListCopyWindowInfo returned nil")
            return false
        }

        // 查找属于 snap.pid 且层在菜单栏之上的灵动岛面板（排除 22pt 状态栏图标）
        var matchedBounds: CGRect?
        for info in infoList {
            guard let ownerPid = info[kCGWindowOwnerPID as String] as? Int32, ownerPid == snap.pid else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary else { continue }
            var rect = CGRect.zero
            guard CGRectMakeWithDictionaryRepresentation(boundsDict, &rect) else { continue }
            // 状态栏图标宽度较小且高度一般 <= 25；灵动岛胶囊宽 >= 140、高 >= 28
            if rect.width >= 100 && rect.height >= 26 {
                matchedBounds = rect
                break
            }
        }

        guard let bounds = matchedBounds else {
            print("FAIL: could not find on-screen SessionIsland panel for pid=\(snap.pid)")
            return false
        }

        let dw = abs(Double(bounds.width) - snap.stageWidth)
        let dh = abs(Double(bounds.height) - snap.stageHeight)
        let pass = (dw == 0.0 && dh == 0.0)
        print("pid=\(snap.pid) CGWindowBounds=\(bounds.width)x\(bounds.height)@(\(bounds.origin.x),\(bounds.origin.y)) stageSize=\(snap.stageWidth)x\(snap.stageHeight) delta=(\(dw),\(dh)) expanded=\(snap.isExpanded)")
        print(pass ? "R3 GEOMETRY PASS (0.0px error)" : "R3 GEOMETRY FAIL (non-zero transparent hotzone)")
        return pass
    }
}
