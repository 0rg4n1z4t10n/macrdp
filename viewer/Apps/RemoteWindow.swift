// macrdp viewer: a window here that shows one of the remote app's. The
// remote window's own title bar and buttons are in its picture, so this one
// has none; its shape and shadow come from the picture's transparency.

#if os(macOS)
import AppKit
import QuartzCore

protocol RemoteWindowEvents: AnyObject {
    func remotePoint(_ window: RemoteWindow, _ event: NSEvent) -> CGPoint
    func mouse(_ window: RemoteWindow, moved event: NSEvent)
    func mouseLeft(_ window: RemoteWindow)
    func mouse(_ window: RemoteWindow, button: Int, down: Bool, _ event: NSEvent)
    func scroll(_ window: RemoteWindow, _ event: NSEvent)
    func gesture(_ window: RemoteWindow, _ event: NSEvent)
    func key(_ window: RemoteWindow, _ event: NSEvent, down: Bool)
    func flags(_ window: RemoteWindow, _ event: NSEvent)
    func becameKey(_ window: RemoteWindow)
    func resignedKey(_ window: RemoteWindow)
    func resized(_ window: RemoteWindow, live: Bool)
    func minimised(_ window: RemoteWindow, _ now: Bool)
    func cursor() -> NSCursor
}

/// Where the picture goes. Pictures come on a decoding queue and are shown from there.
final class RemotePictureView: NSView {
    weak var remote: RemoteWindow?
    private let holder = CALayer()
    private let picture = CALayer()
    private let shape = CALayer()
    let ink = GuideInk()
    private let lock = NSLock()
    private var size = CGSize.zero
    private var part = CGSize(width: 1, height: 1) // of the image, the window's
    private var shown: [CVPixelBuffer] = []
    private(set) var pictures = 0
    private var tracking: NSTrackingArea?
    var lastDown: NSEvent?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        holder.masksToBounds = true
        holder.anchorPoint = .zero
        picture.anchorPoint = .zero
        shape.anchorPoint = .zero
        picture.contentsGravity = .resize
        shape.contentsGravity = .resize
        layer?.addSublayer(holder)
        holder.addSublayer(picture)
        layer?.addSublayer(ink.layer)
        size = frame.size
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func setFrameSize(_ s: NSSize) {
        super.setFrameSize(s)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        lock.lock()
        size = s
        place()
        lock.unlock()
        CATransaction.commit()
    }

    /// With the lock held, in a transaction.
    private func place() {
        holder.frame = CGRect(origin: .zero, size: size)
        shape.frame = CGRect(origin: .zero, size: size)
        picture.frame = CGRect(x: 0, y: 0, width: size.width / part.width, height: size.height / part.height)
    }

    private static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let srgbList = srgb.copyPropertyList()

    func show(_ p: RemoteWindowPicture) {
        guard let surface = CVPixelBufferGetIOSurface(p.image)?.takeUnretainedValue() else { return }
        // The remote screen was captured in sRGB: shown as anything else, colours shift.
        if let list = Self.srgbList { IOSurfaceSetValue(surface, "IOSurfaceColorSpace" as CFString, list) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        lock.lock()
        part = CGSize(width: Double(p.width) / Double(CVPixelBufferGetWidth(p.image)),
                      height: Double(p.height) / Double(CVPixelBufferGetHeight(p.image)))
        picture.contents = surface
        if p.maskChanged || pictures == 0 {
            shape.contents = p.mask
            holder.mask = p.mask == nil ? nil : shape
        }
        place()
        shown.append(p.image)
        if shown.count > 3 { shown.removeFirst() }
        pictures += 1
        lock.unlock()
        CATransaction.commit()
        CATransaction.flush()
    }

    // MARK: Events

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect, .cursorUpdate], owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    private var events: RemoteWindowEvents? { remote?.events }

    override func resetCursorRects() { if let c = events?.cursor() { addCursorRect(bounds, cursor: c) } }
    override func cursorUpdate(with event: NSEvent) { events?.cursor().set() }

    override func mouseMoved(with event: NSEvent) { remote.map { events?.mouse($0, moved: event) } }
    override func mouseExited(with event: NSEvent) { remote.map { events?.mouseLeft($0) } }
    override func mouseDragged(with event: NSEvent) { remote.map { events?.mouse($0, moved: event) } }
    override func rightMouseDragged(with event: NSEvent) { remote.map { events?.mouse($0, moved: event) } }
    override func otherMouseDragged(with event: NSEvent) { remote.map { events?.mouse($0, moved: event) } }
    override func mouseDown(with event: NSEvent) {
        lastDown = event
        remote.map { events?.mouse($0, button: 0, down: true, event) }
    }
    override func mouseUp(with event: NSEvent) { remote.map { events?.mouse($0, button: 0, down: false, event) } }
    override func rightMouseDown(with event: NSEvent) { remote.map { events?.mouse($0, button: 1, down: true, event) } }
    override func rightMouseUp(with event: NSEvent) { remote.map { events?.mouse($0, button: 1, down: false, event) } }
    override func otherMouseDown(with event: NSEvent) { remote.map { events?.mouse($0, button: event.buttonNumber, down: true, event) } }
    override func otherMouseUp(with event: NSEvent) { remote.map { events?.mouse($0, button: event.buttonNumber, down: false, event) } }
    override func scrollWheel(with event: NSEvent) { remote.map { events?.scroll($0, event) } }
    override func magnify(with event: NSEvent) { remote.map { events?.gesture($0, event) } }
    override func rotate(with event: NSEvent) { remote.map { events?.gesture($0, event) } }
    override func smartMagnify(with event: NSEvent) { remote.map { events?.gesture($0, event) } }
    override func swipe(with event: NSEvent) { remote.map { events?.gesture($0, event) } }
    override func quickLook(with event: NSEvent) { remote.map { events?.gesture($0, event) } }
    override func pressureChange(with event: NSEvent) { remote.map { events?.gesture($0, event) } }
    override func keyDown(with event: NSEvent) { remote.map { events?.key($0, event, down: true) } }
    override func keyUp(with event: NSEvent) { remote.map { events?.key($0, event, down: false) } }
    override func flagsChanged(with event: NSEvent) { remote.map { events?.flags($0, event) } }

    /// Shortcuts go to the remote app, whose menus hold them.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, let w = remote, w.isKeyWindow else { return false }
        // This Mac's own few, while the remote app gets no keys.
        guard w.controlled else {
            guard event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command else { return false }
            switch event.charactersIgnoringModifiers {
            case "q": NSApp.terminate(nil)
            case "h": NSApp.hide(nil)
            case "m": w.miniaturize(nil)
            default: return false
            }
            return true
        }
        events?.key(w, event, down: true)
        return true
    }
}

/// An NSPanel, so that menus and popovers can take clicks without the app's key window changing.
final class RemoteWindow: NSPanel, NSWindowDelegate {
    private(set) var state: RemoteWindowState
    weak var events: RemoteWindowEvents?
    let view: RemotePictureView
    private var applying = false
    private(set) var isShown = false
    /// While the remote app is only watched, its windows keep the size they have there.
    var controlled = true {
        didSet { if controlled != oldValue, !styleMask.contains(.fullScreen) { styleMask = style(state) } }
    }
    var wantedSize: CGSize?

    init(state: RemoteWindowState, frame: NSRect, events: RemoteWindowEvents) {
        self.state = state
        self.events = events
        view = RemotePictureView(frame: NSRect(origin: .zero, size: frame.size))
        super.init(contentRect: frame, styleMask: Self.style(state), backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isFloatingPanel = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        isMovable = true
        isMovableByWindowBackground = false
        acceptsMouseMovedEvents = true
        animationBehavior = .none
        tabbingMode = .disallowed
        isExcludedFromWindowsMenu = state.attached
        contentView = view
        view.remote = self
        delegate = self
        title = state.title
        initialFirstResponder = view
        makeFirstResponder(view)
        levelFromState()
    }

    private func style(_ s: RemoteWindowState) -> NSWindow.StyleMask {
        controlled ? Self.style(s) : Self.style(s).subtracting(.resizable)
    }

    static func style(_ s: RemoteWindowState) -> NSWindow.StyleMask {
        if s.attached { return [.borderless, .nonactivatingPanel] }
        var m: NSWindow.StyleMask = [.borderless]
        if s.flags.contains(.resizable) { m.insert(.resizable) }
        if s.flags.contains(.minimisable) { m.insert(.miniaturizable) }
        if s.flags.contains(.closable) { m.insert(.closable) }
        return m
    }

    private func levelFromState() {
        if state.attached {
            level = state.flags.contains(.onTop) ? .popUpMenu : .normal
            collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        } else {
            level = state.flags.contains(.onTop) ? .floating : .normal
            collectionBehavior = state.flags.contains(.resizable) ? [.managed, .participatesInCycle, .fullScreenPrimary]
                : [.managed, .participatesInCycle, .fullScreenAuxiliary]
        }
    }

    override var canBecomeKey: Bool { !state.attached }
    override var canBecomeMain: Bool { !state.attached }
    /// The remote Mac has placed it already.
    override func constrainFrameRect(_ r: NSRect, to screen: NSScreen?) -> NSRect { r }

    var topLeft: CGPoint { CGPoint(x: frame.minX, y: frame.maxY) }

    func update(_ s: RemoteWindowState) {
        let old = state
        state = s
        if s.title != title { title = s.title }
        if s.flags != old.flags || s.attached != old.attached {
            let mask = style(s)
            if !styleMask.contains(.fullScreen), mask != styleMask { styleMask = mask }
            levelFromState()
        }
    }

    /// Without telling the remote Mac: this is where it says the window is.
    func apply(_ r: NSRect) {
        guard r != frame else { return }
        applying = true
        setFrame(r, display: true)
        applying = false
    }

    /// Once there is something to see.
    func reveal(key: Bool) {
        guard !isShown else { return }
        isShown = true
        if key { makeKeyAndOrderFront(nil) } else { orderFront(nil) }
    }

    func windowDidResize(_ n: Notification) {
        invalidateShadow()
        if !applying { events?.resized(self, live: inLiveResize) }
    }
    func windowDidEndLiveResize(_ n: Notification) { events?.resized(self, live: false) }
    func windowDidMiniaturize(_ n: Notification) { events?.minimised(self, true) }
    func windowDidDeminiaturize(_ n: Notification) { events?.minimised(self, false) }
    func windowDidBecomeKey(_ n: Notification) { events?.becameKey(self) }
    func windowDidResignKey(_ n: Notification) { events?.resignedKey(self) }
}
#endif
