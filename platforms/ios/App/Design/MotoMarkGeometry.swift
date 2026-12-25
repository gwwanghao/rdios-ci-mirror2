import CoreGraphics
import Foundation

/// Geometry of the round-display mark, shared by the app (SwiftUI) and the
/// asset generator (`scripts/ios/render_brand_assets.swift`). CoreGraphics only.
///
/// Mark: a white ring on black, with a thin top dash and a zig-zag route that
/// turns through the ring, ending in a small direction arrow. Coordinates are
/// a 100 × 100 design box, y pointing down.
enum MotoMarkGeometry {
    static let designSize: CGFloat = 100
    static let center = CGPoint(x: 50, y: 50)
    static let ringRadius: CGFloat = 40
    static let ringStrokeWidth: CGFloat = 5.6
    static let routeStrokeWidth: CGFloat = 6.8
    static let dashStrokeWidth: CGFloat = 4.4

    /// Short horizontal bar that floats above the route, like a map tick.
    private static let dashY: CGFloat = 21.5
    private static let dashMinX: CGFloat = 41
    private static let dashMaxX: CGFloat = 59

    /// The bezel ring, as a centre-line path (stroke with `ringStrokeWidth`, round caps).
    static func ringCenterline() -> CGPath {
        let path = CGMutablePath()
        path.addEllipse(in: CGRect(x: center.x - ringRadius, y: center.y - ringRadius,
                                   width: ringRadius * 2, height: ringRadius * 2))
        return path
    }

    /// Top dash, zig-zag route and the left branch, as centre lines.
    static func routeCenterline() -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 50, y: 27))
        path.addLine(to: CGPoint(x: 50, y: 33))
        path.addLine(to: CGPoint(x: 58, y: 40.5))
        path.addLine(to: CGPoint(x: 51, y: 48))
        path.addLine(to: CGPoint(x: 51, y: 56))
        path.addLine(to: CGPoint(x: 55.5, y: 60.5))
        path.addLine(to: CGPoint(x: 55.5, y: 64))
        return path
    }

    /// Horizontal branch entering the route from the left.
    static func branchCenterline() -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 30, y: 55.5))
        path.addLine(to: CGPoint(x: 47, y: 55.5))
        return path
    }

    /// The small direction arrow, a filled triangle with softened corners.
    static func arrow() -> CGPath {
        let backTop = CGPoint(x: 59, y: 55)
        let tip = CGPoint(x: 69.5, y: 61.5)
        let backBottom = CGPoint(x: 60, y: 68)
        let path = CGMutablePath()
        path.move(to: backTop)
        path.addArc(tangent1End: tip, tangent2End: backBottom, radius: 1.4)
        path.addArc(tangent1End: backBottom, tangent2End: backTop, radius: 1.4)
        path.addArc(tangent1End: backTop, tangent2End: tip, radius: 1.4)
        path.closeSubpath()
        return path
    }

    static func ringOutline() -> CGPath {
        ringCenterline().copy(strokingWithWidth: ringStrokeWidth, lineCap: .round,
                              lineJoin: .round, miterLimit: 4)
    }

    static func routeOutline() -> CGPath {
        let path = CGMutablePath()
        path.addPath(routeCenterline().copy(strokingWithWidth: routeStrokeWidth,
                                            lineCap: .round, lineJoin: .round, miterLimit: 4))
        path.addPath(branchCenterline().copy(strokingWithWidth: routeStrokeWidth,
                                             lineCap: .round, lineJoin: .round, miterLimit: 4))
        path.addPath(dashCenterline().copy(strokingWithWidth: dashStrokeWidth,
                                           lineCap: .round, lineJoin: .round, miterLimit: 4))
        return path
    }

    private static func dashCenterline() -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: dashMinX, y: dashY))
        path.addLine(to: CGPoint(x: dashMaxX, y: dashY))
        return path
    }

    /// Transform mapping the design box into `rect`, preserving aspect ratio.
    static func transform(into rect: CGRect) -> CGAffineTransform {
        let scale = min(rect.width, rect.height) / designSize
        let dx = rect.midX - designSize * scale / 2
        let dy = rect.midY - designSize * scale / 2
        return CGAffineTransform(translationX: dx, y: dy).scaledBy(x: scale, y: scale)
    }

    static func path(_ source: CGPath, in rect: CGRect) -> CGPath {
        var transform = transform(into: rect)
        return source.copy(using: &transform) ?? source
    }
}
