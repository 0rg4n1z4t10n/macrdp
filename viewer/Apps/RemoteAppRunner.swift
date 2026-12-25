// macrdp viewer: one remote app, run as an app of this Mac, with a process,
// Dock icon and menu bar of its own (RemoteAppBundle makes the bundle).

#if os(macOS)
import AppKit
import Network

struct RemoteAppConfig: Codable {
    var host: String
    var port: UInt16
    var bonjour: Bool
    var user: String
    var password: String?
    /// A bundle identifier or a path on the remote Mac.
    var app: String
    var name: String
    var codec: UInt8
    var fps: Int
    var mode: ViewerMode
    /// The certificate the viewer trusts that Mac by (its SHA-256).
    var certificate: String?

    init(host: String, port: UInt16 = 3399, bonjour: Bool = false, user: String, password: String? = nil, app: String, name: String,
         codec: UInt8 = 0, fps: Int = 60, mode: ViewerMode = .control) {
        (self.host, self.port, self.bonjour, self.user, self.password) = (host, port, bonjour, user, password)
        (self.app, self.name, self.codec, self.fps, self.mode) = (app, name, codec, fps, mode)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(host: try c.decode(String.self, forKey: .host), port: try c.decodeIfPresent(UInt16.self, forKey: .port) ?? 3399,
                  bonjour: try c.decodeIfPresent(Bool.self, forKey: .bonjour) ?? false, user: try c.decode(String.self, forKey: .user),
                  password: try c.decodeIfPresent(String.self, forKey: .password), app: try c.decode(String.self, forKey: .app),
                  name: try c.decode(String.self, forKey: .name), codec: try c.decodeIfPresent(UInt8.self, forKey: .codec) ?? 0,
                  fps: try c.decodeIfPresent(Int.self, forKey: .fps) ?? 60,
                  mode: try c.decodeIfPresent(ViewerMode.self, forKey: .mode) ?? .control)
        certificate = try c.decodeIfPresent(String.self, forKey: .certificate)
    }

    var hostKey: String { bonjour ? "bonjour:" + host : host + ":\(port)" }
    var account: String { (bonjour ? "bonjour:" : "") + host + "|" + user }
    var endpoint: NWEndpoint {
        bonjour ? .service(name: host, type: "_macrdp._tcp", domain: "local.", interface: nil)
            : .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? 3399)
    }
}

final class RemoteAppRunner: NSObject, NSApplicationDelegate, RemoteWindowEvents {
    private let config: RemoteAppConfig
    private let session: RemoteAppSession
    private var windows: [UInt32: RemoteWindow] = [:]
    private let shownLock = NSLock()
    private var views: [UInt32: RemotePictureView] = [:]
    /// Pictures of windows not made here yet.
    private var waiting: [UInt32: RemoteWindowPicture] = [:]
    private var app: RemoteAppInfo?
    private var menu: RemoteMenu?
    private var front: UInt32 = 0
    private var focusSent: UInt32 = 0
    private var arrow = NSCursor.arrow
    private var modifiers = NSEvent.ModifierFlags()
    private var clipboardCount = 0
    private var clipboardTries = 0
    private var clipboardTimer: Timer?
    private var hiddenByRemote = false
    private var guideCursor: NSCursor?
    private var shownMode = ViewerMode.control
    private var mode: ViewerMode { session.modes.mode }
    private var ending = false
    private let sound = RemoteSound()

    static func run(_ config: RemoteAppConfig) -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let runner = RemoteAppRunner(config)
        app.delegate = runner
        withExtendedLifetime(runner) { app.run() }
        exit(0)
    }

    init(_ config: RemoteAppConfig) {
        self.config = config
        var o = RemoteAppSession.Options()
        o.user = config.user
        o.password = config.password ?? ""
        o.codec = ViewerCodec(rawValue: config.codec) ?? .auto
        o.fps = config.fps
        o.mode = config.mode
        o.name = Person.name
        session = RemoteAppSession(endpoint: config.endpoint, hostKey: config.hostKey, options: o)
        super.init()
        if let c = config.certificate { CertificateStore.remember(c, for: config.hostKey) }
    }

    // MARK: Life

    func applicationDidFinishLaunching(_ n: Notification) {
        let bar = NSMenu()
        let item = NSMenuItem()
        item.submenu = NSMenu(title: config.name)
        item.submenu?.addItem(withTitle: "Quit \(config.name)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        bar.addItem(item)
        NSApp.mainMenu = bar

        session.onWelcome = { [weak self] _ in
            guard let self else { return }
            self.modeChanged()
            if let p = self.config.password, !p.isEmpty { Keychain.save(p, for: self.config.account) }
            self.session.act(self.usesPointer ? .usePointer : .sparePointer)
            let screens = NSScreen.screens
            let largest = screens.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height } ?? NSScreen.main
            self.session.open(app: self.config.app, screen: largest?.frame.size ?? CGSize(width: 1440, height: 900),
                              scale: Double(screens.map(\.backingScaleFactor).max() ?? 2))
            self.sendClipboard(always: true)
        }
        session.onClose = { [weak self] message in self?.closed(message) }
        session.onMode = { [weak self] in self?.modeChanged() }
        session.onApp = { [weak self] info in self?.appChanged(info) }
        session.onWindow = { [weak self] s in self?.windowChanged(s) }
        session.onWindowGone = { [weak self] id in self?.windowGone(id) }
        session.onDrag = { [weak self] id in self?.drag(id) }
        session.onFront = { [weak self] id in self?.frontChanged(id) }
        session.onCursorShape = { [weak self] image, hot in self?.cursorChanged(image, hot) }
        session.onClipboard = { [weak self] data in self?.receiveClipboard(data) }
        session.onSound = { [weak self] d in self?.sound.play(d) }
        session.onPicture = { [weak self] p in self?.show(p) }
        session.start()

        clipboardCount = NSPasteboard.general.changeCount
        clipboardTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            if NSApp.isActive { self?.sendClipboard() }
        }
    }

    private func appChanged(_ info: RemoteAppInfo) {
        switch info.state {
        case .running:
            app = info
            menu = RemoteMenu(session: session, pid: info.pid, name: info.name)
        case .gone:
            ending = true
            NSApp.terminate(nil)
        case .failed:
            closed(info.why)
        case .hidden:
            hiddenByRemote = true
            NSApp.hide(nil)
        case .shown:
            hiddenByRemote = false
            NSApp.unhide(nil)
        }
    }

    private func closed(_ message: String?) {
        guard !ending else { return }
        ending = true
        for w in windows.values { w.orderOut(nil) }
        if session.signInRefused { Keychain.forget(config.account) }
        if let message {
            let a = NSAlert()
            a.messageText = "\(config.name) can’t be shown."
            a.informativeText = message
            NSApp.activate(ignoringOtherApps: true)
            a.runModal()
        }
        NSApp.terminate(nil)
    }

    /// Quit asks the remote app, which may have something to save.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // An app that is only watched is not this side's to quit.
        if ending || app == nil || mode != .control {
            session.stop()
            return .terminateNow
        }
        session.act(.quit)
        return .terminateCancel
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let m = NSMenu()
        for choice in ViewerMode.allCases.reversed() {
            let i = m.addItem(withTitle: choice.label, action: session.modes.allows(choice) ? #selector(chooseMode(_:)) : nil, keyEquivalent: "")
            i.target = self
            i.tag = Int(choice.rawValue)
            i.state = choice == mode ? .on : .off
        }
        m.addItem(.separator())
        let pointer = m.addItem(withTitle: "Use That Mac’s Own Pointer", action: #selector(switchPointer), keyEquivalent: "")
        pointer.target = self
        pointer.state = usesPointer ? .on : .off
        m.addItem(withTitle: "Disconnect from \(config.host)", action: #selector(disconnect), keyEquivalent: "").target = self
        return m
    }

    @objc private func chooseMode(_ sender: NSMenuItem) {
        guard let m = ViewerMode(rawValue: UInt8(clamping: sender.tag)) else { return }
        session.setMode(m)
        modeChanged()
    }

    private func modeChanged() {
        let now = mode
        guideCursor = now == .guide ? GuidePointer.image(session.modes.colour).map {
            NSCursor(image: NSImage(cgImage: $0, size: GuidePointer.size), hotSpot: GuidePointer.tip)
        } : nil
        showCursor()
        guard now != shownMode else { return }
        shownMode = now
        modifiers = []
        for w in windows.values {
            w.controlled = now == .control
            w.view.ink.clear()
        }
        guard now == .control else { return }
        focusSent = 0
        sendClipboard()
        if let w = NSApp.keyWindow as? RemoteWindow { becameKey(w) }
    }

    /// For an app that takes no notice of clicks that don't come from the pointer. System Settings loses some.
    private var usesPointer: Bool {
        get { UserDefaults.standard.object(forKey: "UsePointer") as? Bool ?? (config.app == "com.apple.systempreferences") }
        set { UserDefaults.standard.set(newValue, forKey: "UsePointer") }
    }

    @objc private func switchPointer() {
        usesPointer.toggle()
        session.act(usesPointer ? .usePointer : .sparePointer)
    }

    /// The app stays open on the remote Mac.
    @objc private func disconnect() {
        ending = true
        NSApp.terminate(nil)
    }

    func applicationDidBecomeActive(_ n: Notification) {
        sendClipboard()
        if hiddenByRemote { session.act(.unhide) }
        if let w = NSApp.keyWindow as? RemoteWindow { becameKey(w) }
    }

    func applicationDidResignActive(_ n: Notification) {
        // An open menu closes when its app is left.
        if windows.values.contains(where: { $0.state.attached && $0.state.flags.contains(.onTop) && $0.isVisible }) {
            session.key(0x35, down: true)
            session.key(0x35, down: false)
        }
        releaseKeys()
        focusSent = 0
        session.act(.stepBack)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows {
            if let w = windows.values.first(where: { $0.state.flags.contains(.minimised) }) { w.deminiaturize(nil) }
            else { session.open(app: config.app, screen: .zero, scale: 0) }
        }
        return false
    }

    // MARK: Windows

    private func place(_ s: RemoteWindowState) -> NSRect {
        let size = s.frame.size
        if s.attached, let p = windows[s.parent] {
            let x = p.frame.minX + s.frame.minX - p.state.frame.minX
            let top = p.frame.maxY - (s.frame.minY - p.state.frame.minY)
            return NSRect(x: x, y: top - size.height, width: size.width, height: size.height)
        }
        if let w = windows[s.instead] {
            return NSRect(x: w.frame.minX, y: w.frame.maxY - size.height, width: size.width, height: size.height)
        }
        let screen = NSScreen.main ?? NSScreen.screens[0]
        var r = NSRect(x: screen.frame.minX + s.frame.minX, y: screen.frame.maxY - s.frame.minY - size.height,
                       width: size.width, height: size.height)
        if !s.attached {
            let v = screen.visibleFrame
            r.origin.x = max(v.minX, min(r.origin.x, v.maxX - r.width))
            r.origin.y = min(v.maxY - r.height, max(r.origin.y, v.minY))
        }
        return r
    }

    private func windowChanged(_ s: RemoteWindowState) {
        guard let w = windows[s.id], w.state.attached == s.attached else {
            let rebuilt = windows[s.id] != nil
            if let old = windows[s.id] { remove(old) }
            let w = RemoteWindow(state: s, frame: place(s), events: self)
            w.controlled = mode == .control
            windows[s.id] = w
            shownLock.lock()
            views[s.id] = w.view
            let early = waiting.removeValue(forKey: s.id)
            shownLock.unlock()
            if let early { show(early) }
            if rebuilt { session.wantPicture(s.id) }
            if s.flags.contains(.minimised) { w.miniaturize(nil) }
            return
        }
        let old = w.state
        w.update(s)
        if s.flags.contains(.minimised) != old.flags.contains(.minimised) {
            if s.flags.contains(.minimised) { if !w.isMiniaturized { w.miniaturize(nil) } }
            else if w.isMiniaturized { w.deminiaturize(nil) }
        }
        if s.flags.contains(.fullScreen) != w.styleMask.contains(.fullScreen), s.flags.contains(.fullScreen) != old.flags.contains(.fullScreen) {
            w.toggleFullScreen(nil)
            return
        }
        guard s.frame != old.frame, !w.styleMask.contains(.fullScreen) else { return }
        if s.attached { w.apply(place(s)); return }
        if w.inLiveResize { return }
        if s.flags.contains(.ourDoing) {
            // The app settled for another size than the one asked for.
            if let wanted = w.wantedSize {
                if wanted != s.frame.size { settle(w) }
            } else {
                w.apply(NSRect(x: w.frame.minX, y: w.frame.maxY - s.frame.height, width: s.frame.width, height: s.frame.height))
            }
            return
        }
        var r = w.frame
        let top = r.maxY - (s.frame.minY - old.frame.minY)
        r.origin.x += s.frame.minX - old.frame.minX
        r.size = s.frame.size
        r.origin.y = top - r.height
        w.apply(r)
    }

    /// Once it has had time to resize, the window takes the size the app gave it.
    private func settle(_ w: RemoteWindow) {
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(settled(_:)), object: w)
        perform(#selector(settled(_:)), with: w, afterDelay: 0.25, inModes: [.common])
    }

    @objc private func settled(_ w: RemoteWindow) {
        guard !w.inLiveResize, !w.styleMask.contains(.fullScreen), windows[w.state.id] === w else { return }
        w.wantedSize = nil
        let size = w.state.frame.size
        guard size != w.frame.size else { return }
        w.apply(NSRect(x: w.frame.minX, y: w.frame.maxY - size.height, width: size.width, height: size.height))
    }

    private func remove(_ w: RemoteWindow) {
        shownLock.lock()
        views.removeValue(forKey: w.state.id)
        shownLock.unlock()
        windows.removeValue(forKey: w.state.id)
        w.parent?.removeChildWindow(w)
        w.orderOut(nil)
        w.close()
    }

    private func windowGone(_ id: UInt32) {
        shownLock.lock()
        waiting.removeValue(forKey: id)
        shownLock.unlock()
        guard let w = windows[id] else { return }
        remove(w)
        if focusSent == id { focusSent = 0 }
    }

    /// The window's decoding queue.
    private func show(_ p: RemoteWindowPicture) {
        shownLock.lock()
        let view = views[p.window]
        if view == nil { waiting[p.window] = p }
        shownLock.unlock()
        guard let view else { return }
        let first = view.pictures == 0
        view.show(p)
        guard first || p.maskChanged else { return }
        DispatchQueue.main.async {
            guard let w = self.windows[p.window], w.view === view else { return }
            if first { self.reveal(w) }
            w.invalidateShadow()
        }
    }

    private func reveal(_ w: RemoteWindow) {
        guard !w.state.flags.contains(.minimised) else { return }
        if w.state.attached {
            w.apply(place(w.state))
            // Menus go above everything; a sheet or popover moves with its window.
            if !w.state.flags.contains(.onTop), let p = windows[w.state.parent] { p.addChildWindow(w, ordered: .above) }
            w.reveal(key: false)
        } else {
            let first = !windows.values.contains { $0.isShown && !$0.state.attached }
            if first { NSApp.activate(ignoringOtherApps: true) }
            w.reveal(key: first || front == w.state.id || front == 0)
        }
    }

    private func frontChanged(_ id: UInt32) {
        front = id
        focusSent = id
        guard let w = windows[id], w.isShown, !w.isKeyWindow, NSApp.isActive else { return }
        w.makeKeyAndOrderFront(nil)
    }

    private func drag(_ id: UInt32) {
        guard let w = windows[id], NSEvent.pressedMouseButtons & 1 != 0, let down = w.view.lastDown else { return }
        w.performDrag(with: down)
        // The release goes to the window server, not to the view.
        session.button(0, down: false, id, at: remotePoint(w, down))
    }

    // MARK: Events

    func remotePoint(_ w: RemoteWindow, _ event: NSEvent) -> CGPoint {
        let p = w.view.convert(event.locationInWindow, from: nil)
        let b = w.view.bounds.size, s = w.state.frame.size
        guard b.width > 0, b.height > 0 else { return p }
        return CGPoint(x: p.x * s.width / b.width, y: p.y * s.height / b.height)
    }

    func mouse(_ w: RemoteWindow, moved event: NSEvent) {
        if mode == .guide { w.view.ink.move(w.view.convert(event.locationInWindow, from: nil)) }
        session.move(w.state.id, to: remotePoint(w, event))
    }
    func mouseLeft(_ w: RemoteWindow) { session.leave(w.state.id) }

    func mouse(_ w: RemoteWindow, button: Int, down: Bool, _ event: NSEvent) {
        if mode != .control {
            let p = w.view.convert(event.locationInWindow, from: nil)
            // The remote app is not told, so what moves the window is up to here.
            if down, button == 0, mode == .watch || (p.y < 28 && !w.state.attached) { return w.performDrag(with: event) }
            guard mode == .guide, button == 0 else { return }
            if down { w.view.ink.press(p, session.modes.colour) } else { w.view.ink.release(p) }
            return session.button(button, down: down, w.state.id, at: remotePoint(w, event))
        }
        if down { sync(event.modifierFlags) }
        if down, !w.state.attached, focusSent != w.state.id {
            focusSent = w.state.id
            session.focus(w.state.id)
        }
        session.button(button, down: down, w.state.id, at: remotePoint(w, event))
    }

    func scroll(_ w: RemoteWindow, _ event: NSEvent) {
        var dx = Double(event.scrollingDeltaX), dy = Double(event.scrollingDeltaY)
        if !event.hasPreciseScrollingDeltas { dx *= 10; dy *= 10 }
        session.scroll(w.state.id, at: remotePoint(w, event), dx: dx, dy: dy, phase: event.phase.sent,
                       momentum: event.momentumPhase.sentMomentum)
    }

    func gesture(_ w: RemoteWindow, _ event: NSEvent) {
        for g in RemoteGesture.from(event) { session.gesture(g, w.state.id, at: remotePoint(w, event)) }
    }

    private static let modifierKeys: [(NSEvent.ModifierFlags, UInt16)] = [
        (.shift, 0x38), (.control, 0x3B), (.option, 0x3A), (.command, 0x37), (.function, 0x3F),
    ]

    /// Presses and lifts the remote modifiers so that they are what this event has.
    private func sync(_ now: NSEvent.ModifierFlags) {
        for (flag, code) in Self.modifierKeys where now.contains(flag) != modifiers.contains(flag) {
            if flag == .function { continue }
            session.key(code, down: now.contains(flag))
        }
        modifiers = now.intersection([.shift, .control, .option, .command])
    }

    private func releaseKeys() {
        session.releaseAll()
        modifiers = []
    }

    func key(_ w: RemoteWindow, _ event: NSEvent, down: Bool) {
        guard mode == .control else { return }
        if down {
            // What was copied here has to be there before a paste.
            if event.modifierFlags.contains(.command) { sendClipboard() }
            sync(event.modifierFlags)
        }
        session.key(event.keyCode, down: down)
        // macOS sends no key-up while Command is held.
        if down, event.modifierFlags.contains(.command) { session.key(event.keyCode, down: false) }
    }

    func flags(_ w: RemoteWindow, _ event: NSEvent) {
        guard mode == .control else { return }
        if event.keyCode == 0x39 {
            session.key(0x39, down: true)
            session.key(0x39, down: false)
            return
        }
        sync(event.modifierFlags)
    }

    func becameKey(_ w: RemoteWindow) {
        guard mode == .control, !w.state.attached, focusSent != w.state.id || !NSApp.isActive else { return }
        focusSent = w.state.id
        session.focus(w.state.id)
    }

    func resignedKey(_ w: RemoteWindow) { releaseKeys() }

    func resized(_ w: RemoteWindow, live: Bool) {
        guard !w.styleMask.contains(.fullScreen) || w.state.flags.contains(.fullScreen) else { return }
        let size = w.frame.size
        if w.wantedSize != size {
            w.wantedSize = size
            session.resize(w.state.id, to: size)
        }
        if !live { settle(w) }
    }

    func minimised(_ w: RemoteWindow, _ now: Bool) {
        guard now != w.state.flags.contains(.minimised) else { return }
        session.act(now ? .minimise : .restore, on: w.state.id)
    }

    func cursor() -> NSCursor { mode == .control ? arrow : guideCursor ?? .arrow }

    private func cursorChanged(_ image: CGImage?, _ hot: CGPoint) {
        if let image {
            let k = NSScreen.screens.map(\.backingScaleFactor).max() ?? 2
            arrow = NSCursor(image: NSImage(cgImage: image, size: NSSize(width: CGFloat(image.width) / k, height: CGFloat(image.height) / k)),
                             hotSpot: NSPoint(x: hot.x / k, y: hot.y / k))
        } else {
            arrow = .arrow
        }
        showCursor()
    }

    private func showCursor() {
        let at = NSEvent.mouseLocation
        for w in windows.values where w.isVisible {
            w.invalidateCursorRects(for: w.view)
            if w.frame.contains(at), NSWindow.windowNumber(at: at, belowWindowWithWindowNumber: 0) == w.windowNumber { cursor().set() }
        }
    }

    // MARK: The clipboard

    private func sendClipboard(always: Bool = false) {
        guard mode == .control else { return }
        let pb = NSPasteboard.general
        if pb.changeCount != clipboardCount || always {
            clipboardCount = pb.changeCount
            clipboardTries = 8
        }
        // An app empties it first and fills it a moment later.
        guard clipboardTries > 0 else { return }
        let packed = Clipboard.pack(pb)
        clipboardTries = packed == nil ? clipboardTries - 1 : 0
        if let packed { session.setClipboard(packed) }
    }

    private func receiveClipboard(_ data: Data) {
        let items = Clipboard.unpack(data)
        guard !items.isEmpty else { return }
        let pb = NSPasteboard.general
        clipboardCount = pb.clearContents()
        clipboardTries = 0
        pb.writeObjects(items)
    }
}
#endif
