import AppKit
import FlockKit

@MainActor
enum MenuBird {
    static func image(_ indicator: MenuActivity.Indicator) -> NSImage {
        let image = NSImage(size: CGSize(width: 21, height: 18), flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.setLineCap(.round)
            context.setLineJoin(.round)
            switch indicator {
            case .idle:
                sleeping(in: context)
            case .working:
                flying(in: context)
            case .waiting:
                context.setLineWidth(1.95)
                context.move(to: CGPoint(x: 18.375, y: 10.325))
                context.addLine(to: CGPoint(x: 18.375, y: 13.225))
                context.strokePath()
                context.fillEllipse(in: CGRect(x: 17.3, y: 15.2, width: 2.16, height: 2.16))
                flying(in: context)
            case .done:
                context.setLineWidth(1.8)
                context.move(to: CGPoint(x: 14.4, y: 14.5))
                context.addLine(to: CGPoint(x: 16.5, y: 16.6))
                context.addLine(to: CGPoint(x: 20, y: 11.8))
                context.strokePath()
                flying(in: context)
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    nonisolated private static func sleeping(in context: CGContext) {
        context.move(to: CGPoint(x: 1.96, y: 10.16))
        context.addCurve(to: CGPoint(x: 10.82, y: 8.04), control1: CGPoint(x: 5.16, y: 11.1), control2: CGPoint(x: 6.26, y: 8.08))
        context.addLine(to: CGPoint(x: 9.42, y: 7.39))
        context.addQuadCurve(to: CGPoint(x: 9.55, y: 7.07), control: CGPoint(x: 9.08, y: 7.19))
        context.addLine(to: CGPoint(x: 11.18, y: 6.81))
        context.addCurve(to: CGPoint(x: 14.92, y: 4.45), control1: CGPoint(x: 12.42, y: 6.6), control2: CGPoint(x: 12.52, y: 4.45))
        context.addCurve(to: CGPoint(x: 18.08, y: 8.27), control1: CGPoint(x: 17.54, y: 4.45), control2: CGPoint(x: 17.96, y: 6.76))
        context.addCurve(to: CGPoint(x: 12.36, y: 14.39), control1: CGPoint(x: 18.33, y: 11.43), control2: CGPoint(x: 17.47, y: 14.39))
        context.addCurve(to: CGPoint(x: 1.6, y: 10.52), control1: CGPoint(x: 7.91, y: 14.39), control2: CGPoint(x: 4.32, y: 13.55))
        context.addQuadCurve(to: CGPoint(x: 1.96, y: 10.16), control: CGPoint(x: 1.18, y: 9.91))
        context.fillPath()

        context.setLineWidth(1.18)
        context.move(to: CGPoint(x: 3.7, y: 2.65))
        context.addLine(to: CGPoint(x: 6.7, y: 2.65))
        context.addLine(to: CGPoint(x: 3.7, y: 5.65))
        context.addLine(to: CGPoint(x: 6.7, y: 5.65))
        context.strokePath()

        context.setBlendMode(.clear)
        context.setLineWidth(0.69)
        context.move(to: CGPoint(x: 13.33, y: 6.97))
        context.addQuadCurve(to: CGPoint(x: 14.68, y: 6.87), control: CGPoint(x: 14, y: 7.52))
        context.strokePath()

        context.setLineWidth(0.97)
        context.move(to: CGPoint(x: 5.8, y: 12.04))
        context.addCurve(to: CGPoint(x: 12.77, y: 10.46), control1: CGPoint(x: 8.14, y: 11.97), control2: CGPoint(x: 10.45, y: 13.25))
        context.move(to: CGPoint(x: 8.02, y: 8.02))
        context.addCurve(to: CGPoint(x: 15.73, y: 8.66), control1: CGPoint(x: 11.54, y: 6.99), control2: CGPoint(x: 12.84, y: 10.09))
        context.strokePath()
    }

    nonisolated private static func flying(in context: CGContext) {
        context.move(to: CGPoint(x: 1.43, y: 3.33))
        context.addCurve(to: CGPoint(x: 10.94, y: 7.04), control1: CGPoint(x: 6.38, y: 2.43), control2: CGPoint(x: 8.65, y: 7.04))
        context.addCurve(to: CGPoint(x: 12.28, y: 5.91), control1: CGPoint(x: 11.39, y: 7.04), control2: CGPoint(x: 11.71, y: 6.6))
        context.addCurve(to: CGPoint(x: 14.38, y: 4.32), control1: CGPoint(x: 13.06, y: 4.97), control2: CGPoint(x: 13.36, y: 4.32))
        context.addCurve(to: CGPoint(x: 17.16, y: 5.78), control1: CGPoint(x: 15.94, y: 4.32), control2: CGPoint(x: 16.05, y: 5.58))
        context.addLine(to: CGPoint(x: 20.75, y: 6.27))
        context.addQuadCurve(to: CGPoint(x: 20.73, y: 6.65), control: CGPoint(x: 21.12, y: 6.52))
        context.addLine(to: CGPoint(x: 17.21, y: 6.75))
        context.addCurve(to: CGPoint(x: 10.29, y: 13), control1: CGPoint(x: 14.64, y: 6.87), control2: CGPoint(x: 16.17, y: 11.23))
        context.addCurve(to: CGPoint(x: 3.56, y: 16.55), control1: CGPoint(x: 8.17, y: 13.64), control2: CGPoint(x: 7.8, y: 14.4))
        context.addQuadCurve(to: CGPoint(x: 3.36, y: 16.24), control: CGPoint(x: 3.07, y: 16.76))
        context.addLine(to: CGPoint(x: 6.56, y: 11.59))
        context.addCurve(to: CGPoint(x: 8.43, y: 9.96), control1: CGPoint(x: 7.1, y: 10.805), control2: CGPoint(x: 7.91, y: 9.96))
        context.addCurve(to: CGPoint(x: 9.39, y: 9.54), control1: CGPoint(x: 8.85, y: 9.96), control2: CGPoint(x: 9.05, y: 9.96))
        context.addCurve(to: CGPoint(x: 1.41, y: 3.81), control1: CGPoint(x: 4.87, y: 9.35), control2: CGPoint(x: 4.65, y: 5.48))
        context.addQuadCurve(to: CGPoint(x: 1.43, y: 3.33), control: CGPoint(x: 0.93, y: 3.52))
        context.fillPath()
        context.setBlendMode(.clear)
        context.fillEllipse(in: CGRect(x: 14.25, y: 5.41, width: 1.42, height: 1.42))
    }
}
