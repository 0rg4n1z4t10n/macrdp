// macrdp viewer: what is pointed out in a remote app's window, drawn here too.
// A window's picture doesn't hold it, as the whole screen's does; the remote
// Mac draws the same (server/guide.m).

#if os(macOS)
import AppKit
import QuartzCore

final class GuideInk {
    let layer = CALayer()
    private var ring: CALayer?
    private var lines: [CALayer] = []
    private var strokes: [CAShapeLayer] = []
    private var path = CGMutablePath()
    private var from: CGPoint?
    private var drawing = false
    private var pressed = 0.0
    private var colour: UInt32 = 0
    private var drawn = 0

    init() { layer.zPosition = 10 }

    private func quietly(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }

    private func pair(_ path: CGPath?) -> CALayer {
        let holder = CALayer()
        strokes = [(GuidePointer.cgColour(0xffffff), 8.0), (GuidePointer.cgColour(colour), 5.0)].map { ink, width in
            let s = CAShapeLayer()
            s.fillColor = nil
            s.strokeColor = ink
            s.lineWidth = width
            s.lineCap = .round
            s.lineJoin = .round
            s.path = path
            holder.addSublayer(s)
            return s
        }
        layer.addSublayer(holder)
        return holder
    }

    func press(_ p: CGPoint, _ colour: UInt32) {
        quietly {
            self.colour = colour
            drawn += 1
            from = p
            drawing = false
            pressed = CACurrentMediaTime()
            ring = pair(CGPath(ellipseIn: CGRect(x: p.x - 30, y: p.y - 30, width: 60, height: 60), transform: nil))
        }
    }

    func move(_ p: CGPoint) {
        guard let from, drawing || hypot(p.x - from.x, p.y - from.y) >= 5 else { return }
        quietly {
            if !drawing {
                drawing = true
                ring?.removeFromSuperlayer()
                ring = nil
                path = CGMutablePath()
                path.move(to: from)
                lines.append(pair(nil))
            }
            path.addLine(to: p)
            let now = path.copy()
            for s in strokes { s.path = now }
        }
    }

    func release(_ p: CGPoint) {
        guard from != nil else { return }
        move(p)
        from = nil
        if let r = ring { fade(r, after: max(1.2 - (CACurrentMediaTime() - pressed), 0)) }
        ring = nil
        let last = drawn
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, self.drawn == last else { return }
            for l in self.lines { self.fade(l, after: 0) }
            self.lines.removeAll()
        }
    }

    func clear() {
        from = nil
        ring = nil
        lines.removeAll()
        layer.sublayers = nil
    }

    private func fade(_ l: CALayer, after: Double) {
        CATransaction.begin()
        CATransaction.setCompletionBlock { l.removeFromSuperlayer() }
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = 1
        a.toValue = 0
        a.beginTime = CACurrentMediaTime() + after
        a.duration = 0.5
        a.fillMode = .forwards
        a.isRemovedOnCompletion = false
        l.add(a, forKey: "fade")
        CATransaction.commit()
    }
}
#endif
