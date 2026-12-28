import AppKit
import Foundation

public enum SessionIslandEntry {
    @MainActor
    public static func run() {
        let args = CommandLine.arguments
        if DiagnosticsCLI.handle(args) {
            return
        }
        if args.contains("--dump-sessions") || args.contains("--dump-recent") {
            let items = args.contains("--dump-recent")
                ? SessionMonitor.dumpRecentSessionsSync()
                : SessionMonitor.dumpSessionsSync()
            if args.contains("--explain") {
                printExplainTable(items)
                return
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            if let data = try? encoder.encode(items),
               let str = String(data: data, encoding: .utf8) {
                print(str)
            } else {
                print("[]")
            }
            return
        }

        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    private static func printExplainTable(_ items: [SessionItem]) {
        print("SessionIsland --dump-sessions --explain (\(items.count) items)")
        for it in items {
            let p = it.provider.rawValue.padding(toLength: 11, withPad: " ", startingAt: 0)
            let phaseLabel = it.statusLabelOverride.map { "\(it.phase.rawValue)(\($0))" } ?? it.phase.rawValue
            let ph = phaseLabel.padding(toLength: 22, withPad: " ", startingAt: 0)
            let parentTag = it.parentKey.map { " [parent:\($0)]" } ?? ""
            let exp = it.explain ?? "<none>"
            print("[\(p)] \(ph) \(it.rawId) | \(it.title.prefix(36))\(parentTag) | explain: \(exp)")
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let monitor = SessionMonitor.shared

    func applicationDidFinishLaunching(_ notification: Notification) {
        monitor.start()
        IslandWindowController.shared.setup(monitor: monitor)
        if CommandLine.arguments.contains("--trigger-ax-prompt") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                if !SessionNavigator.shared.isAccessibilityTrusted() {
                    SessionNavigator.shared.triggerSystemAccessibilityPrompt()
                }
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        IslandWindowController.shared.teardown()
        monitor.stop()
        ViewReceiptStore.shared.flush()
        SQLiteConnectionPool.shared.closeAll()
    }
}
