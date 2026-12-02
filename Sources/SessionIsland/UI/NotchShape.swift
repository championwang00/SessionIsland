import SwiftUI

/// 统一连续可插值液态灵动岛几何形状：
/// - `dockProgress = 1.0`：贴顶刘海水滴态，顶部紧贴 `minY` 并向左右漾开反向粘连肩角
/// - `dockProgress = 0.0`：自由悬空圆角矩形态，顶部四角为光滑正向圆角
/// 通过单调 y 向三次贝塞尔曲线实现任意 `0.0...1.0` 中间值无自交、无尖刺连续形变
struct LiquidIslandShape: InsettableShape {
    var dockProgress: CGFloat
    var topFlareRadius: CGFloat
    var detachedCornerRadius: CGFloat
    var bottomCornerRadius: CGFloat
    var insetAmount: CGFloat = 0

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>> {
        get {
            AnimatablePair(
                AnimatablePair(dockProgress, topFlareRadius),
                AnimatablePair(detachedCornerRadius, bottomCornerRadius)
            )
        }
        set {
            dockProgress = newValue.first.first
            topFlareRadius = newValue.first.second
            detachedCornerRadius = newValue.second.first
            bottomCornerRadius = newValue.second.second
        }
    }

    init(
        dockProgress: CGFloat = 1.0,
        topFlareRadius: CGFloat = 8,
        detachedCornerRadius: CGFloat = 14,
        bottomCornerRadius: CGFloat = 18,
        insetAmount: CGFloat = 0
    ) {
        self.dockProgress = dockProgress
        self.topFlareRadius = topFlareRadius
        self.detachedCornerRadius = detachedCornerRadius
        self.bottomCornerRadius = bottomCornerRadius
        self.insetAmount = insetAmount
    }

    func inset(by amount: CGFloat) -> LiquidIslandShape {
        var copy = self
        copy.insetAmount += amount
        return copy
    }

    func path(in rect: CGRect) -> Path {
        let insetRect = rect.insetBy(dx: insetAmount, dy: insetAmount)
        guard insetRect.width > 1, insetRect.height > 1 else {
            return Path()
        }

        let d = min(max(dockProgress, 0), 1)
        let kappa: CGFloat = 0.5522847498

        let maxFlare = min(max(0, topFlareRadius), insetRect.width * 0.16, insetRect.height * 0.45)
        let flare = maxFlare * d

        let leftWallX = insetRect.minX + flare
        let rightWallX = insetRect.maxX - flare
        let bodyWidth = max(1, rightWallX - leftWallX)

        let maxTopDetachR = min(max(0, detachedCornerRadius), bodyWidth * 0.48, insetRect.height * 0.50)
        let topDetachR = maxTopDetachR * (1.0 - d)
        let topY = flare + topDetachR

        let botR = min(
            max(0, bottomCornerRadius),
            bodyWidth * 0.48,
            max(0, insetRect.height - topY)
        )

        let minY = insetRect.minY
        let maxY = insetRect.maxY

        // 顶部左右起终点：d=1 时在 minX / maxX，d=0 时收进至 minX+topDetachR / maxX-topDetachR
        let leftTopStart = CGPoint(x: insetRect.minX + topDetachR, y: minY)
        let leftWallTop = CGPoint(x: leftWallX, y: minY + topY)
        let leftC1 = CGPoint(
            x: leftTopStart.x + (2.0 / 3.0) * flare - kappa * topDetachR,
            y: minY
        )
        let leftC2 = CGPoint(
            x: leftWallX,
            y: minY + (1.0 / 3.0) * flare + (1.0 - kappa) * topDetachR
        )

        let rightTopEnd = CGPoint(x: insetRect.maxX - topDetachR, y: minY)
        let rightWallTop = CGPoint(x: rightWallX, y: minY + topY)
        let rightC1 = CGPoint(
            x: rightWallX,
            y: minY + (1.0 / 3.0) * flare + (1.0 - kappa) * topDetachR
        )
        let rightC2 = CGPoint(
            x: rightTopEnd.x - (2.0 / 3.0) * flare + kappa * topDetachR,
            y: minY
        )

        var path = Path()
        path.move(to: leftTopStart)

        // 左上角肩部/圆角过渡
        path.addCurve(to: leftWallTop, control1: leftC1, control2: leftC2)

        // 左侧壁 -> 左下圆角
        let leftBottomStart = CGPoint(x: leftWallX, y: maxY - botR)
        let leftBottomEnd = CGPoint(x: leftWallX + botR, y: maxY)
        path.addLine(to: leftBottomStart)
        if botR > 0.01 {
            path.addCurve(
                to: leftBottomEnd,
                control1: CGPoint(x: leftWallX, y: maxY - (1.0 - kappa) * botR),
                control2: CGPoint(x: leftWallX + (1.0 - kappa) * botR, y: maxY)
            )
        }

        // 底边 -> 右下圆角
        let rightBottomStart = CGPoint(x: rightWallX - botR, y: maxY)
        let rightBottomEnd = CGPoint(x: rightWallX, y: maxY - botR)
        path.addLine(to: rightBottomStart)
        if botR > 0.01 {
            path.addCurve(
                to: rightBottomEnd,
                control1: CGPoint(x: rightWallX - (1.0 - kappa) * botR, y: maxY),
                control2: CGPoint(x: rightWallX, y: maxY - (1.0 - kappa) * botR)
            )
        }

        // 右侧壁 -> 右上角肩部/圆角过渡
        path.addLine(to: rightWallTop)
        path.addCurve(to: rightTopEnd, control1: rightC1, control2: rightC2)

        path.closeSubpath()
        return path
    }
}

/// 原生刘海灵动岛外轮廓（向后兼容包装，内部代理给 `LiquidIslandShape`）
struct NotchShape: InsettableShape {
    var topCornerRadius: CGFloat
    var bottomCornerRadius: CGFloat
    var insetAmount: CGFloat = 0

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(topCornerRadius, bottomCornerRadius) }
        set {
            topCornerRadius = newValue.first
            bottomCornerRadius = newValue.second
        }
    }

    init(topCornerRadius: CGFloat = 8, bottomCornerRadius: CGFloat = 18, insetAmount: CGFloat = 0) {
        self.topCornerRadius = topCornerRadius
        self.bottomCornerRadius = bottomCornerRadius
        self.insetAmount = insetAmount
    }

    func inset(by amount: CGFloat) -> NotchShape {
        var copy = self
        copy.insetAmount += amount
        return copy
    }

    func path(in rect: CGRect) -> Path {
        LiquidIslandShape(
            dockProgress: 1.0,
            topFlareRadius: topCornerRadius,
            detachedCornerRadius: 0,
            bottomCornerRadius: bottomCornerRadius,
            insetAmount: insetAmount
        ).path(in: rect)
    }
}

/// 用于紧凑态及进行中卡片标签的脉冲呼吸指示器（TimelineView 余弦波驱动，LazyVStack 滚动与非激活面板下也 100% 流畅呼吸）
struct PulseDotView: View {
    let color: Color
    let isPulsing: Bool
    var size: CGFloat = 7

    var body: some View {
        if isPulsing {
            TimelineView(.periodic(from: .now, by: 1.0 / 24.0)) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                let wave = (sin(t * 3.4) + 1.0) * 0.5 // 0.0 ... 1.0
                ZStack {
                    Circle()
                        .fill(color.opacity(0.42 * (1.0 - wave * 0.65)))
                        .frame(width: size * 2.3, height: size * 2.3)
                        .scaleEffect(0.68 + 0.62 * wave)

                    Circle()
                        .fill(color)
                        .frame(width: size, height: size)
                        .opacity(0.48 + 0.52 * wave)
                        .scaleEffect(0.85 + 0.20 * wave)
                        .shadow(color: color.opacity(0.75 * wave), radius: 3)
                }
                .frame(width: size * 2.2, height: size * 2.2)
            }
        } else {
            Circle()
                .fill(color)
                .frame(width: size, height: size)
                .frame(width: size * 1.6, height: size * 1.6)
        }
    }
}
