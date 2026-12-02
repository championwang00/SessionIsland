import Foundation
import os

/// P2-4：统一可观测性（os_signpost + os.Logger，可在 Instruments 直接查看）
enum Obs {
    static let subsystem = "com.chaopiwang.SessionIsland"

    static let collectLog = Logger(subsystem: subsystem, category: "collect")
    static let jumpLog = Logger(subsystem: subsystem, category: "jump")
    static let uiLog = Logger(subsystem: subsystem, category: "ui")

    static let collectSignpost = OSSignposter(subsystem: subsystem, category: "collect")
    static let jumpSignpost = OSSignposter(subsystem: subsystem, category: "jump")
    static let uiSignpost = OSSignposter(subsystem: subsystem, category: "ui")
}
