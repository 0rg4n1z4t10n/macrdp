// macrdp viewer on the Mac: the Mac's screen in a window, with the keyboard,
// mouse and trackpad sent as they are (the Mac's own key codes, pixel
// scrolling with its phases, so momentum and rubber-banding feel native).
// The pointer is drawn here, in the shape the Mac shows, so it moves with
// no delay at all.

#if os(macOS)
import AppKit
import AVFoundation
import SwiftUI

enum Screen {
    static var pixelSize: CGSize {
        let s = NSScreen.main ?? NSScreen.screens.first
        let size = s?.frame.size ?? CGSize(width: 1920, height: 1080)
        let scale = s?.backingScaleFactor ?? 2
        return CGSize(width: size.width * scale, height: size.height * scale)
    }
}

struct RemoteScreen: NSViewRepresentable {
    let model: ViewerModel
    let mode: ViewerMode
    func makeNSView(context: Context) -> MacScreenView { MacScreenView(model: model) }
    func updateNSView(_ view: MacScreenView, context: Context) { view.updateCursor() }
}

final class MacScreenView: NSView {
    private let model: ViewerModel
    private var tracking: NSTrackingArea?
    private var cursor = NSCursor.arrow
    private var shapeKey: ObjectIdentifier?
    private var guideColour: UInt32?
    private var shownMode: ViewerMode?
    private var swipes: SwipeTap?
    private var observers: [NSObjectProtocol] = []

    init(model: ViewerModel) {
        self.model = model
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(model.renderer.layer)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
        window?.acceptsMouseMovedEvents = true
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        if let window {
            observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in self?.model.session?.leave() })
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in self?.updateSwipes() })
            }
            observers.append(NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in self?.updateSwipes() })
        }
        updateSwipes()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        model.renderer.layer.frame = bounds
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect, .cursorUpdate, .mouseEnteredAndExited],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    // MARK: The pointer

    func updateCursor() {
        if shownMode != model.mode {
            shownMode = model.mode
            shapeKey = nil
            guideColour = nil
            if model.mode == .watch { show(.arrow) }
            updateSwipes()
        }
        if model.mode == .watch { return }
        if model.mode == .guide {
            let colour = model.session?.modes.colour ?? 0
            guard colour != guideColour, let image = GuidePointer.image(colour) else { return }
            guideColour = colour
            return show(NSCursor(image: NSImage(cgImage: image, size: GuidePointer.size), hotSpot: GuidePointer.tip))
        }
        guard let image = model.cursorImage else {
            if shapeKey != nil {
                shapeKey = nil
                cursor = NSCursor.arrow
                window?.invalidateCursorRects(for: self)
            }
            return
        }
        let key = ObjectIdentifier(image)
        guard key != shapeKey else { return }
        shapeKey = key
        // The shape is in picture pixels: show it at the size it has on the Mac.
        let scale = pictureScale
        let size = NSSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
        let ns = NSImage(cgImage: image, size: size)
        show(NSCursor(image: ns, hotSpot: NSPoint(x: model.cursorHot.x / scale, y: model.cursorHot.y / scale)))
    }

    private func show(_ new: NSCursor) {
        cursor = new
        window?.invalidateCursorRects(for: self)
        if let w = window, w.isKeyWindow, bounds.contains(convert(w.mouseLocationOutsideOfEventStream, from: nil)) { new.set() }
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: cursor)
    }

    override func cursorUpdate(with event: NSEvent) { cursor.set() }

    // MARK: Picture geometry

    private var pictureSize: CGSize {
        guard let w = model.welcome else { return CGSize(width: 1, height: 1) }
        return CGSize(width: w.width, height: w.height)
    }

    /// Where the picture is drawn in this view.
    private var pictureRect: CGRect { AVMakeRect(aspectRatio: pictureSize, insideRect: bounds) }

    /// Picture pixels per view point.
    private var pictureScale: CGFloat {
        let r = pictureRect
        return r.width > 0 ? pictureSize.width / r.width : 1
    }

    private func picturePoint(_ event: NSEvent) -> CGPoint {
        let p = convert(event.locationInWindow, from: nil)
        let r = pictureRect
        guard r.width > 0, r.height > 0 else { return .zero }
        return CGPoint(x: (p.x - r.minX) / r.width * pictureSize.width,
                       y: (p.y - r.minY) / r.height * pictureSize.height)
    }

    // MARK: Mouse

    override func mouseMoved(with event: NSEvent) { move(event) }
    override func mouseDragged(with event: NSEvent) { move(event) }
    override func rightMouseDragged(with event: NSEvent) { move(event) }
    override func otherMouseDragged(with event: NSEvent) { move(event) }

    override func mouseExited(with event: NSEvent) { model.session?.leave() }

    private func move(_ event: NSEvent) {
        let p = picturePoint(event)
        model.session?.move(x: p.x, y: p.y)
    }

    private func button(_ event: NSEvent, _ b: Int, _ down: Bool) {
        if down, model.mode == .watch || (model.mode == .guide && b != 0) { model.refused() }
        let p = picturePoint(event)
        model.session?.button(b, down: down, x: p.x, y: p.y)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        button(event, 0, true)
    }
    override func mouseUp(with event: NSEvent) { button(event, 0, false) }
    override func rightMouseDown(with event: NSEvent) { button(event, 1, true) }
    override func rightMouseUp(with event: NSEvent) { button(event, 1, false) }
    override func otherMouseDown(with event: NSEvent) { button(event, event.buttonNumber == 2 ? 2 : Int(event.buttonNumber), true) }
    override func otherMouseUp(with event: NSEvent) { button(event, event.buttonNumber == 2 ? 2 : Int(event.buttonNumber), false) }

    override func scrollWheel(with event: NSEvent) {
        var dx = Double(event.scrollingDeltaX), dy = Double(event.scrollingDeltaY)
        if !event.hasPreciseScrollingDeltas { dx *= 10; dy *= 10 }
        // Pixels on the Mac are picture pixels times the Mac's own scale;
        // the deltas are in points, which is what the Mac wants.
        model.session?.scroll(dx: dx, dy: dy, phase: event.phase.sent, momentum: event.momentumPhase.sentMomentum)
    }

    override func magnify(with event: NSEvent) { gesture(event) }
    override func rotate(with event: NSEvent) { gesture(event) }
    override func smartMagnify(with event: NSEvent) { gesture(event) }
    override func swipe(with event: NSEvent) { gesture(event) }
    override func quickLook(with event: NSEvent) { gesture(event) }
    override func pressureChange(with event: NSEvent) { gesture(event) }

    private func gesture(_ event: NSEvent) {
        for g in RemoteGesture.from(event) { model.session?.gesture(g) }
    }

    /// Spaces and Mission Control: the remote Mac's, when this window is in use and it is to have them.
    private func updateSwipes() {
        guard window?.isKeyWindow == true, SwipesFor.chosen != .thisMac else {
            swipes?.stop()
            swipes = nil
            return
        }
        guard swipes == nil else { return }
        swipes = SwipeTap(wanted: { [weak self] in self?.takesSwipes ?? false }, send: { [weak self] in self?.model.session?.gesture($0) })
    }

    private var takesSwipes: Bool {
        guard let w = window, w.isKeyWindow, model.mode == .control, model.welcome?.takesGestures == true else { return false }
        switch SwipesFor.chosen {
        case .thisMac: return false
        case .remote: return w.frame.contains(NSEvent.mouseLocation)
        case .remoteInFullScreen: return w.styleMask.contains(.fullScreen)
        }
    }

    // MARK: Keyboard

    override func keyDown(with event: NSEvent) {
        if model.mode != .control { return model.refused() }
        model.session?.key(event.keyCode, down: true)
    }
    override func keyUp(with event: NSEvent) { model.session?.key(event.keyCode, down: false) }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Command shortcuts go to the Mac being controlled, as in Windows App.
        guard model.mode == .control else { return super.performKeyEquivalent(with: event) }
        guard window?.firstResponder === self, event.type == .keyDown else { return false }
        model.session?.key(event.keyCode, down: true)
        return true
    }

    override func flagsChanged(with event: NSEvent) {
        let flag: NSEvent.ModifierFlags
        switch event.keyCode {
        case 0x38, 0x3C: flag = .shift
        case 0x3B, 0x3E: flag = .control
        case 0x3A, 0x3D: flag = .option
        case 0x37, 0x36: flag = .command
        case 0x39: flag = .capsLock
        case 0x3F: flag = .function
        default: return
        }
        if event.keyCode == 0x39 {
            // Caps Lock: one press toggles it on the Mac.
            model.session?.key(0x39, down: true)
            model.session?.key(0x39, down: false)
            return
        }
        model.session?.key(event.keyCode, down: event.modifierFlags.contains(flag))
    }

    override func resignFirstResponder() -> Bool {
        model.session?.releaseAll()
        return super.resignFirstResponder()
    }
}
#endif
