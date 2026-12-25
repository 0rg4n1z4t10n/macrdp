// macrdp viewer on iPhone and iPad: the Mac's screen, with the screen used as
// a trackpad (as Windows App's mouse mode): drag one finger to move the
// pointer, tap to click, tap with two fingers for a right click, drag two
// fingers to scroll, touch and hold then drag to drag. Pinch and turn two
// fingers, tap twice with two for smart zoom, and swipe three for Spaces,
// Mission Control and App Expose, as on a Mac's trackpad. A mouse or trackpad
// on an iPad moves the pointer directly. Keyboards (on-screen or attached)
// type on the Mac.

#if os(iOS)
import AVFoundation
import SwiftUI
import UIKit

enum Screen {
    /// The screen's size in pixels, held sideways (the Mac's shape).
    static var pixelSize: CGSize {
        let b = UIScreen.main.nativeBounds.size
        return CGSize(width: max(b.width, b.height), height: min(b.width, b.height))
    }
}

struct RemoteScreen: UIViewRepresentable {
    let model: ViewerModel
    let mode: ViewerMode
    func makeUIView(context: Context) -> PhoneScreenView {
        let v = PhoneScreenView(model: model)
        PhoneScreenView.current = v
        return v
    }
    func updateUIView(_ view: PhoneScreenView, context: Context) { view.updateCursor() }
}

struct ScreenControls: View {
    @EnvironmentObject var model: ViewerModel
    @State private var shown = true

    var body: some View {
        VStack {
            Spacer()
            HStack(spacing: 14) {
                Spacer()
                if shown {
                    ModeMenu(model: model) { Image(systemName: model.mode.symbol) }
                    Button { PhoneScreenView.current?.toggleKeyboard() } label: {
                        Image(systemName: "keyboard")
                    }
                    Button { PhoneScreenView.current?.sendEscape() } label: {
                        Text("esc").font(.system(size: 13, weight: .semibold))
                    }
                    Button { model.copySummary() } label: {
                        Image(systemName: "doc.on.clipboard")
                    }
                    Button(role: .destructive) { model.disconnect() } label: {
                        Image(systemName: "xmark")
                    }
                }
                Button { withAnimation { shown.toggle() } } label: {
                    Image(systemName: shown ? "chevron.right" : "chevron.left")
                }
            }
            .font(.system(size: 18))
            .foregroundStyle(.white)
            .padding(10)
            .background(.black.opacity(0.45), in: Capsule())
            .padding(10)
        }
    }
}

final class PhoneScreenView: UIView, UIKeyInput, UIGestureRecognizerDelegate {
    static weak var current: PhoneScreenView?

    private let model: ViewerModel
    private let cursorLayer = CALayer()
    private var shapeKey: ObjectIdentifier?
    private var shownMode: ViewerMode?
    private var guideImage: CGImage?
    /// Where our pointer is, in picture pixels.
    private var pointer = CGPoint(x: 100, y: 100)
    private var lastPan = CGPoint.zero
    private var lastScroll = CGPoint.zero
    private var dragging = false
    private let pinch = UIPinchGestureRecognizer()
    private let turn = UIRotationGestureRecognizer()
    private var swipeKind = RemoteGesture.dock
    private var momentum: CADisplayLink?
    private var momentumVelocity = CGPoint.zero

    init(model: ViewerModel) {
        self.model = model
        super.init(frame: .zero)
        backgroundColor = .black
        isMultipleTouchEnabled = true
        layer.addSublayer(model.renderer.layer)
        cursorLayer.zPosition = 10
        cursorLayer.magnificationFilter = .nearest
        layer.addSublayer(cursorLayer)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(onPan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        addGestureRecognizer(pan)

        let scroll = UIPanGestureRecognizer(target: self, action: #selector(onScroll(_:)))
        scroll.minimumNumberOfTouches = 2
        scroll.maximumNumberOfTouches = 2
        scroll.allowedScrollTypesMask = .all
        addGestureRecognizer(scroll)

        let tap = UITapGestureRecognizer(target: self, action: #selector(onTap(_:)))
        tap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        addGestureRecognizer(tap)

        let rightTap = UITapGestureRecognizer(target: self, action: #selector(onRightTap(_:)))
        rightTap.numberOfTouchesRequired = 2
        rightTap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        addGestureRecognizer(rightTap)

        let smartZoom = UITapGestureRecognizer(target: self, action: #selector(onSmartZoom(_:)))
        smartZoom.numberOfTouchesRequired = 2
        smartZoom.numberOfTapsRequired = 2
        addGestureRecognizer(smartZoom)
        rightTap.require(toFail: smartZoom)

        pinch.addTarget(self, action: #selector(onPinch(_:)))
        pinch.delegate = self
        addGestureRecognizer(pinch)
        turn.addTarget(self, action: #selector(onTurn(_:)))
        turn.delegate = self
        addGestureRecognizer(turn)

        let swipe = UIPanGestureRecognizer(target: self, action: #selector(onSwipe(_:)))
        swipe.minimumNumberOfTouches = 3
        swipe.maximumNumberOfTouches = 3
        addGestureRecognizer(swipe)

        let hold = UILongPressGestureRecognizer(target: self, action: #selector(onHold(_:)))
        hold.minimumPressDuration = 0.35
        hold.allowableMovement = 10_000
        hold.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        hold.delegate = self
        addGestureRecognizer(hold)
        pan.require(toFail: hold)

        let hover = UIHoverGestureRecognizer(target: self, action: #selector(onHover(_:)))
        addGestureRecognizer(hover)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        model.renderer.layer.frame = bounds
        placeCursor()
        CATransaction.commit()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { UIApplication.shared.isIdleTimerDisabled = true }
    }

    // MARK: Geometry

    private var pictureSize: CGSize {
        guard let w = model.welcome else { return CGSize(width: 1, height: 1) }
        return CGSize(width: w.width, height: w.height)
    }
    private var pictureRect: CGRect { AVMakeRect(aspectRatio: pictureSize, insideRect: bounds) }
    /// Picture pixels per view point.
    private var scale: CGFloat {
        let r = pictureRect
        return r.width > 0 ? pictureSize.width / r.width : 1
    }

    private func toPicture(_ p: CGPoint) -> CGPoint {
        let r = pictureRect
        guard r.width > 0 else { return .zero }
        return CGPoint(x: (p.x - r.minX) * scale, y: (p.y - r.minY) * scale)
    }

    private func clampPointer() {
        let s = pictureSize
        pointer.x = min(max(pointer.x, 0), s.width - 1)
        pointer.y = min(max(pointer.y, 0), s.height - 1)
    }

    // MARK: The pointer

    func updateCursor() {
        if model.mode != shownMode {
            shownMode = model.mode
            shapeKey = nil
            guideImage = nil
        }
        if model.mode == .guide {
            if guideImage == nil {
                guideImage = GuidePointer.image(model.session?.modes.colour ?? 0)
                cursorLayer.contents = guideImage
            }
            return placeCursor()
        }
        if let image = model.cursorImage {
            let key = ObjectIdentifier(image)
            if key != shapeKey {
                shapeKey = key
                cursorLayer.contents = image
            }
        }
        if !dragging && model.phase == .connected {
            // The Mac moved its pointer itself (or another client did).
            let p = model.remoteCursor
            if abs(p.x - pointer.x) > 2 || abs(p.y - pointer.y) > 2, lastPan == .zero {
                pointer = p
            }
        }
        placeCursor()
    }

    private func placeCursor() {
        if model.mode == .guide {
            let r = pictureRect
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            cursorLayer.isHidden = false
            cursorLayer.frame = CGRect(origin: CGPoint(x: r.minX + pointer.x / scale - GuidePointer.tip.x,
                                                       y: r.minY + pointer.y / scale - GuidePointer.tip.y), size: GuidePointer.size)
            CATransaction.commit()
            return
        }
        // While watching, the Mac's pointer is in the picture.
        guard model.mode == .control, let image = model.cursorImage else {
            cursorLayer.isHidden = true
            return
        }
        cursorLayer.isHidden = false
        let r = pictureRect
        let s = 1 / scale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorLayer.frame = CGRect(x: r.minX + (pointer.x - model.cursorHot.x) * s,
                                   y: r.minY + (pointer.y - model.cursorHot.y) * s,
                                   width: CGFloat(image.width) * s, height: CGFloat(image.height) * s)
        CATransaction.commit()
    }

    /// Whether what was just done has no use in this mode.
    private func refuses(_ least: ViewerMode) -> Bool {
        if model.mode >= least { return false }
        model.refused()
        return true
    }

    private func sendPointer() {
        clampPointer()
        placeCursor()
        model.session?.move(x: pointer.x, y: pointer.y)
    }

    // MARK: Touch as a trackpad

    @objc private func onPan(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: self)
        switch g.state {
        case .began:
            if refuses(.guide) { return }
            lastPan = t
        case .changed:
            let dx = t.x - lastPan.x, dy = t.y - lastPan.y
            lastPan = t
            // Faster moves go further, as on a Mac trackpad.
            let v = g.velocity(in: self)
            let speed = sqrt(v.x * v.x + v.y * v.y)
            let gain = 1.2 + min(speed / 800, 2.0)
            pointer.x += dx * scale * gain
            pointer.y += dy * scale * gain
            sendPointer()
        default:
            lastPan = .zero
        }
    }

    @objc private func onTap(_ g: UITapGestureRecognizer) {
        click(0)
    }

    @objc private func onRightTap(_ g: UITapGestureRecognizer) { click(1) }

    private func click(_ b: Int) {
        if refuses(b == 0 ? .guide : .control) { return }
        model.session?.button(b, down: true, x: pointer.x, y: pointer.y)
        model.session?.button(b, down: false, x: pointer.x, y: pointer.y)
    }

    @objc private func onHold(_ g: UILongPressGestureRecognizer) {
        let p = g.location(in: self)
        switch g.state {
        case .began:
            if refuses(.guide) { return }
            dragging = true
            lastPan = p
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            model.session?.button(0, down: true, x: pointer.x, y: pointer.y)
        case .changed:
            pointer.x += (p.x - lastPan.x) * scale * 1.5
            pointer.y += (p.y - lastPan.y) * scale * 1.5
            lastPan = p
            sendPointer()
        default:
            dragging = false
            lastPan = .zero
            model.session?.button(0, down: false, x: pointer.x, y: pointer.y)
        }
    }

    @objc private func onScroll(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: self)
        switch g.state {
        case .began:
            if refuses(.control) { return }
            stopMomentum()
            lastScroll = t
            model.session?.scroll(dx: 0, dy: 0, phase: 1)
        case .changed:
            let dx = t.x - lastScroll.x, dy = t.y - lastScroll.y
            lastScroll = t
            // Points on the phone are about points on the Mac.
            model.session?.scroll(dx: Double(dx * 1.5), dy: Double(dy * 1.5), phase: 2)
        default:
            model.session?.scroll(dx: 0, dy: 0, phase: 3)
            let v = g.velocity(in: self)
            startMomentum(CGPoint(x: v.x * 1.5, y: v.y * 1.5))
        }
    }

    private static func phase(_ s: UIGestureRecognizer.State) -> Int {
        switch s {
        case .began: return 1
        case .changed: return 2
        case .ended: return 3
        default: return 4
        }
    }

    @objc private func onPinch(_ g: UIPinchGestureRecognizer) {
        model.session?.gesture(RemoteGesture(RemoteGesture.magnify, phase: Self.phase(g.state), value: Double(g.scale - 1)))
        g.scale = 1
    }

    @objc private func onTurn(_ g: UIRotationGestureRecognizer) {
        // Degrees, and the other way round, on a Mac.
        model.session?.gesture(RemoteGesture(RemoteGesture.rotate, phase: Self.phase(g.state), value: Double(-g.rotation) * 180 / .pi))
        g.rotation = 0
    }

    @objc private func onSmartZoom(_ g: UITapGestureRecognizer) {
        model.session?.gesture(RemoteGesture(RemoteGesture.smartMagnify))
    }

    /// Half the screen is one space.
    @objc private func onSwipe(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: self), v = g.velocity(in: self)
        if g.state == .began { swipeKind = RemoteGesture.dock + (abs(v.y) > abs(v.x) ? 1 : 0) }
        let sideways = swipeKind == RemoteGesture.dock
        let whole = Double(sideways ? bounds.width : bounds.height) / 2
        guard whole > 0 else { return }
        let done = g.state == .ended || g.state == .cancelled
        model.session?.gesture(RemoteGesture(swipeKind, phase: Self.phase(g.state), value: Double(sideways ? -t.x : -t.y) / whole,
                                             x: done && sideways ? Double(-v.x) / whole : 0, y: done && !sideways ? Double(-v.y) / whole : 0))
    }

    // A fling keeps scrolling and slows down, as the Mac's own momentum does.
    private func startMomentum(_ velocity: CGPoint) {
        guard abs(velocity.x) + abs(velocity.y) > 200 else { return }
        momentumVelocity = velocity
        model.session?.scroll(dx: 0, dy: 0, momentum: 1)
        let link = CADisplayLink(target: self, selector: #selector(momentumStep(_:)))
        link.add(to: .main, forMode: .common)
        momentum = link
    }

    @objc private func momentumStep(_ link: CADisplayLink) {
        let dt = link.targetTimestamp - link.timestamp
        momentumVelocity.x *= pow(0.94, CGFloat(dt * 60))
        momentumVelocity.y *= pow(0.94, CGFloat(dt * 60))
        if abs(momentumVelocity.x) + abs(momentumVelocity.y) < 20 {
            stopMomentum()
            return
        }
        model.session?.scroll(dx: Double(momentumVelocity.x) * dt, dy: Double(momentumVelocity.y) * dt, momentum: 2)
    }

    private func stopMomentum() {
        guard let link = momentum else { return }
        link.invalidate()
        momentum = nil
        model.session?.scroll(dx: 0, dy: 0, momentum: 3)
    }

    // A mouse or trackpad on an iPad: the pointer goes where it is.
    @objc private func onHover(_ g: UIHoverGestureRecognizer) {
        if g.state == .ended { model.session?.leave() }
        guard g.state == .changed || g.state == .began else { return }
        pointer = toPicture(g.location(in: self))
        sendPointer()
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches where t.type == .indirectPointer {
            pointer = toPicture(t.location(in: self))
            clampPointer()
            let b = (event?.buttonMask.contains(.secondary) ?? false) ? 1 : 0
            model.session?.button(b, down: true, x: pointer.x, y: pointer.y)
        }
        super.touchesBegan(touches, with: event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches where t.type == .indirectPointer {
            pointer = toPicture(t.location(in: self))
            sendPointer()
        }
        super.touchesMoved(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches where t.type == .indirectPointer {
            model.session?.button(0, down: false, x: pointer.x, y: pointer.y)
            model.session?.button(1, down: false, x: pointer.x, y: pointer.y)
        }
        super.touchesEnded(touches, with: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        touchesEnded(touches, with: event)
    }

    // MARK: Keyboard

    override var canBecomeFirstResponder: Bool { true }

    func toggleKeyboard() {
        if !isFirstResponder, refuses(.control) { return }
        if isFirstResponder { _ = resignFirstResponder() } else { _ = becomeFirstResponder() }
    }

    func sendEscape() {
        model.session?.key(KeyMap.escapeKey, down: true)
        model.session?.key(KeyMap.escapeKey, down: false)
    }

    var hasText: Bool { true }

    func insertText(_ text: String) {
        switch text {
        case "\n":
            tapKey(KeyMap.returnKey)
        case "\t":
            tapKey(KeyMap.tabKey)
        default:
            model.session?.text(text)
        }
    }

    func deleteBackward() { tapKey(KeyMap.deleteKey) }

    private func tapKey(_ code: UInt16) {
        model.session?.key(code, down: true)
        model.session?.key(code, down: false)
    }

    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var keyboardType: UIKeyboardType = .asciiCapable

    // An attached keyboard sends its keys as they are.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var rest = Set<UIPress>()
        for p in presses {
            if let k = p.key, let code = KeyMap.macKeyCode(hidUsage: k.keyCode.rawValue) {
                model.session?.key(code, down: true)
            } else {
                rest.insert(p)
            }
        }
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var rest = Set<UIPress>()
        for p in presses {
            if let k = p.key, let code = KeyMap.macKeyCode(hidUsage: k.keyCode.rawValue) {
                model.session?.key(code, down: false)
            } else {
                rest.insert(p)
            }
        }
        if !rest.isEmpty { super.pressesEnded(rest, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        pressesEnded(presses, with: event)
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        (g === pinch && other === turn) || (g === turn && other === pinch)
    }
}
#endif
