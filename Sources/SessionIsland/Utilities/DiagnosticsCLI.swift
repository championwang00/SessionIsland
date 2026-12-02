import Foundation

/// 隐藏诊断命令（只读）：用于批次验证与 P2-4 自检扩展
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
}
