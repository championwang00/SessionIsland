import AppKit
import Foundation

/// P2-5：屏幕几何快照（刘海安全区 / 辅助耳朵区 / 副屏 0 菜单栏高度 / 缩放因子）
struct ScreenGeometry: Equatable {
    let localizedName: String
    let frame: NSRect
    let visibleFrame: NSRect
    let menuBarHeight: CGFloat
    let safeAreaTop: CGFloat
    let auxiliaryTopLeftArea: NSRect
    let auxiliaryTopRightArea: NSRect
    let backingScaleFactor: CGFloat

    var hasNotch: Bool {
        safeAreaTop > 0.5
    }

    /// 硬件刘海宽度（仅当存在刘海且左右辅助区有效时非 0）
    var notchWidth: CGFloat {
        guard hasNotch else { return 0 }
        let leftW = auxiliaryTopLeftArea.width
        let rightW = auxiliaryTopRightArea.width
        guard leftW > 0, rightW > 0 else { return 0 }
        return max(0, frame.width - leftW - rightW)
    }

    init(screen: NSScreen) {
        self.localizedName = screen.localizedName
        self.frame = screen.frame
        self.visibleFrame = screen.visibleFrame
        self.menuBarHeight = max(0, screen.frame.maxY - screen.visibleFrame.maxY)
        self.safeAreaTop = screen.safeAreaInsets.top
        self.auxiliaryTopLeftArea = screen.auxiliaryTopLeftArea ?? .zero
        self.auxiliaryTopRightArea = screen.auxiliaryTopRightArea ?? .zero
        self.backingScaleFactor = screen.backingScaleFactor
    }
}

/// R3 静止态几何自检快照（写入 ~/Library/Application Support/SessionIsland/geometry_status.json）
struct IslandGeometrySnapshot: Codable, Equatable {
    let pid: Int32
    let panelWidth: Double
    let panelHeight: Double
    let stageWidth: Double
    let stageHeight: Double
    let isExpanded: Bool
    let isDragging: Bool
    let updatedAt: String
}
