// The apps that the probe of input to one app (inputprobe.m) works on.
//
//   target LOG LAYOUT X Y [front]
//
// A window with views of AppKit and SwiftUI that log what they get, one line
// each: time (CLOCK_UPTIME_RAW, ns), what, details. LAYOUT gets where they are,
// in points from the window's top left. With "front", a small window with a
// text field: the app that somebody at this Mac is using.

import AppKit
import SwiftUI

let arguments = CommandLine.arguments
let log = fopen(arguments[1], "w")!
let layoutPath = arguments[2]
let origin = NSPoint(x: Double(arguments[3])!, y: Double(arguments[4])!)
let isFront = arguments.count > 5

func say(_ what: String, _ detail: String = "") {
    fputs("\(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) \(what) \(detail)\n", log)
    fflush(log)
}

final class Track: NSView {
    let name: String
    let options: NSTrackingArea.Options
    init(_ name: String, _ frame: NSRect, _ options: NSTrackingArea.Options) {
        self.name = name
        self.options = options
        super.init(frame: frame)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func draw(_ r: NSRect) {
        NSColor(srgbRed: 0.85, green: 0.92, blue: 1, alpha: 1).setFill()
        bounds.fill()
        name.draw(at: NSPoint(x: 4, y: 2))
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: options.union([.mouseMoved, .mouseEnteredAndExited, .inVisibleRect]), owner: self))
    }
    func see(_ e: NSEvent, _ what: String) {
        let p = convert(e.locationInWindow, from: nil)
        let counted: [NSEvent.EventType] = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp]
        say("\(name).\(what)", String(format: "%.0f,%.0f clicks %d held %d mods %lx", p.x, p.y, counted.contains(e.type) ? e.clickCount : 0,
                                      NSEvent.pressedMouseButtons, e.modifierFlags.intersection(.deviceIndependentFlagsMask).rawValue))
    }
    override func mouseDown(with e: NSEvent) { window?.makeFirstResponder(self); see(e, "down") }
    override func mouseUp(with e: NSEvent) { see(e, "up") }
    override func mouseDragged(with e: NSEvent) { see(e, "drag") }
    override func rightMouseDown(with e: NSEvent) { see(e, "rightdown") }
    override func rightMouseUp(with e: NSEvent) { see(e, "rightup") }
    override func otherMouseDown(with e: NSEvent) { see(e, "otherdown") }
    override func otherMouseUp(with e: NSEvent) { see(e, "otherup") }
    override func mouseMoved(with e: NSEvent) { see(e, "moved") }
    override func mouseEntered(with e: NSEvent) { see(e, "entered") }
    override func mouseExited(with e: NSEvent) { see(e, "exited") }
    override func scrollWheel(with e: NSEvent) {
        say("\(name).scroll", String(format: "%.1f phase %lx momentum %lx", e.scrollingDeltaY, e.phase.rawValue, e.momentumPhase.rawValue))
    }
    override func keyDown(with e: NSEvent) { say("\(name).key", "\(e.keyCode) '\(e.characters ?? "")'") }
}

final class Source: NSView, NSDraggingSource {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func draw(_ r: NSRect) { NSColor.systemOrange.setFill(); bounds.fill() }
    override func mouseDown(with e: NSEvent) { say("source.down") }
    override func mouseDragged(with e: NSEvent) {
        let item = NSDraggingItem(pasteboardWriter: "dragged" as NSString)
        item.setDraggingFrame(bounds, contents: NSImage(size: bounds.size, flipped: false) { NSColor.red.setFill(); $0.fill(); return true })
        say("source.begin")
        beginDraggingSession(with: [item], event: e, source: self)
    }
    func draggingSession(_ s: NSDraggingSession, sourceOperationMaskFor c: NSDraggingContext) -> NSDragOperation { .copy }
    func draggingSession(_ s: NSDraggingSession, endedAt p: NSPoint, operation: NSDragOperation) {
        say("source.ended", "\(Int(p.x)),\(Int(p.y)) operation \(operation.rawValue)")
    }
}

final class Drop: NSView {
    override init(frame: NSRect) { super.init(frame: frame); registerForDraggedTypes([.string]) }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ r: NSRect) { NSColor.systemGreen.setFill(); bounds.fill() }
    override func draggingEntered(_ s: NSDraggingInfo) -> NSDragOperation { say("drop.entered"); return .copy }
    override func performDragOperation(_ s: NSDraggingInfo) -> Bool { say("drop.dropped"); return true }
}

final class Menued: NSView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func draw(_ r: NSRect) { NSColor.systemPurple.setFill(); bounds.fill() }
    override func menu(for event: NSEvent) -> NSMenu? {
        let m = NSMenu(title: "Context")
        for i in 1...6 { m.addItem(withTitle: "Context \(i)", action: #selector(picked), keyEquivalent: "").target = self }
        let more = m.addItem(withTitle: "More", action: nil, keyEquivalent: "")
        more.submenu = NSMenu(title: "More")
        more.submenu!.addItem(withTitle: "Deep", action: #selector(picked), keyEquivalent: "").target = self
        m.delegate = MenuLog.shared
        return m
    }
    @objc func picked(_ i: NSMenuItem) { say("menu.picked", i.title) }
}

final class MenuLog: NSObject, NSMenuDelegate {
    static let shared = MenuLog()
    func menuWillOpen(_ m: NSMenu) { say("menu.open", m.title) }
    func menuDidClose(_ m: NSMenu) { say("menu.closed", m.title) }
    func menu(_ m: NSMenu, willHighlight i: NSMenuItem?) { say("menu.lit", i?.title ?? "-") }
}

struct Sui: View {
    @State private var text = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Button("SwiftUI") { say("sui.pressed") }.frame(width: 100, height: 24)
                Color.teal.frame(width: 80, height: 24)
                    .onHover { say("sui.hover", "\($0)") }
                    .gesture(DragGesture(minimumDistance: 1)
                        .onChanged { say("sui.drag", "\(Int($0.translation.width))") }
                        .onEnded { say("sui.dragend", "\(Int($0.translation.width))") })
                Color.brown.frame(width: 60, height: 24)
                    .contextMenu { Button("Sui item") { say("menu.picked", "Sui item") } }
            }.frame(height: 24)
            TextField("sui", text: $text).frame(width: 260, height: 24).onChange(of: text) { say("sui.text", $0) }
            ScrollView {
                LazyVStack(alignment: .leading) {
                    ForEach(0..<200) { i in Text("row \(i)").onAppear { say("sui.row", "\(i)") } }
                }
            }.frame(width: 260, height: 60)
        }.frame(width: 300, height: 130, alignment: .topLeading)
    }
}

final class Flipped: NSView {
    override var isFlipped: Bool { true }
}

final class Main: NSObject, NSApplicationDelegate, NSWindowDelegate, NSTextFieldDelegate, NSTextViewDelegate, NSSplitViewDelegate {
    var window: NSWindow!
    var second: NSWindow?
    var named: [String: NSView] = [:]
    var text: NSTextView!

    func add(_ name: String, _ v: NSView) {
        named[name] = v
        window.contentView!.addSubview(v)
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        let bar = NSMenu()
        let app = NSMenu(title: "App"), edit = NSMenu(title: "Edit")
        bar.addItem(withTitle: "App", action: nil, keyEquivalent: "").submenu = app
        bar.addItem(withTitle: "Edit", action: nil, keyEquivalent: "").submenu = edit
        app.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        app.addItem(withTitle: "Hello", action: #selector(hello), keyEquivalent: "j").target = self
        app.addItem(withTitle: "Save", action: #selector(save), keyEquivalent: "s").target = self
        app.addItem(withTitle: "Open", action: #selector(open), keyEquivalent: "o").target = self
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        NSApp.mainMenu = bar

        let size = isFront ? NSSize(width: 300, height: 200) : NSSize(width: 660, height: 440)
        let top = NSScreen.screens[0].frame.maxY
        window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable, .miniaturizable],
                          backing: .buffered, defer: false)
        window.title = isFront ? "Front" : "Target"
        window.delegate = self
        window.setFrameTopLeftPoint(NSPoint(x: origin.x, y: top - origin.y))
        window.contentView = Flipped(frame: NSRect(origin: .zero, size: size))

        NSEvent.addLocalMonitorForEvents(matching: .any) { e in
            if [.appKitDefined, .systemDefined, .periodic].contains(e.type) { return e }
            var line = "type \(e.type.rawValue) window \(e.windowNumber)"
            if ![.keyDown, .keyUp, .flagsChanged].contains(e.type) {
                line += String(format: " at %.0f,%.0f", e.locationInWindow.x, e.locationInWindow.y)
            }
            say("event", line)
            if [.mouseEntered, .mouseExited].contains(e.type), e.trackingNumber < 1 << 32, let c = e.cgEvent {
                let fields = (0..<UInt32(200)).compactMap { f -> String? in
                    let v = c.getIntegerValueField(CGEventField(rawValue: f)!)
                    return v == 0 ? nil : "\(f)=\(v)"
                }
                say("fields", "tracking \(e.trackingNumber) data \(e.userData.map { "\($0)" } ?? "nil") \(fields.joined(separator: " "))")
            }
            return e
        }

        let field = NSTextField(frame: NSRect(x: 20, y: 20, width: 260, height: 24))
        field.delegate = self
        add("field", field)
        if !isFront {
            add("always", Track("always", NSRect(x: 20, y: 56, width: 130, height: 60), .activeAlways))
            add("whenkey", Track("whenkey", NSRect(x: 160, y: 56, width: 120, height: 60), .activeInKeyWindow))
            let button = NSButton(title: "Press", target: self, action: #selector(press))
            button.frame = NSRect(x: 20, y: 124, width: 90, height: 28)
            button.toolTip = "A tooltip"
            add("button", button)
            let pop = NSPopUpButton(frame: NSRect(x: 120, y: 124, width: 160, height: 26))
            pop.addItems(withTitles: ["Red", "Green", "Blue", "Yellow"])
            pop.menu!.delegate = MenuLog.shared
            pop.target = self
            pop.action = #selector(popped)
            add("popup", pop)
            let slider = NSSlider(value: 0, minValue: 0, maxValue: 100, target: self, action: #selector(slid))
            slider.frame = NSRect(x: 20, y: 160, width: 260, height: 24)
            add("slider", slider)
            add("menued", Menued(frame: NSRect(x: 20, y: 194, width: 80, height: 40)))
            add("source", Source(frame: NSRect(x: 110, y: 194, width: 80, height: 40)))
            add("drop", Drop(frame: NSRect(x: 200, y: 194, width: 80, height: 40)))
            let scroll = NSScrollView(frame: NSRect(x: 20, y: 244, width: 260, height: 180))
            scroll.hasVerticalScroller = true
            text = NSTextView(frame: NSRect(x: 0, y: 0, width: 240, height: 180))
            text.string = (1...100).map { "Line \($0) alpha beta gamma" }.joined(separator: "\n")
            text.delegate = self
            text.isVerticallyResizable = true
            text.sizeToFit()
            scroll.documentView = text
            scroll.contentView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: nil) { _ in
                say("text.scrolled", "\(Int(scroll.contentView.bounds.minY))")
            }
            add("text", scroll)
            scroll.scrollerStyle = .legacy
            let split = NSSplitView(frame: NSRect(x: 320, y: 170, width: 300, height: 60))
            split.isVertical = true
            split.dividerStyle = .thick
            for _ in 0..<2 { split.addArrangedSubview(NSView(frame: NSRect(x: 0, y: 0, width: 140, height: 60))) }
            split.delegate = self
            split.setPosition(146, ofDividerAt: 0)
            add("split", split)
            let host = NSHostingView(rootView: Sui())
            host.frame = NSRect(x: 320, y: 20, width: 300, height: 130)
            add("sui", host)
        }
        if !isFront, ProcessInfo.processInfo.environment["SECOND"] != nil {
            second = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
            second!.title = "Second"
            second!.delegate = self
            second!.setFrameTopLeftPoint(NSPoint(x: 120, y: top - 540))
            second!.orderFront(nil)
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if isFront { window.makeFirstResponder(field) }
        var layout: [String: Any] = ["window": window.windowNumber, "pid": getpid()]
        if let second { layout["second"] = second.windowNumber }
        for (k, v) in named {
            let r = v.convert(v.bounds, to: nil)
            layout[k] = [r.minX, window.frame.height - r.maxY, r.width, r.height]
        }
        if let split = named["split"] as? NSSplitView {
            let r = split.convert(split.arrangedSubviews[0].frame, to: nil)
            layout["divider"] = [r.maxX, window.frame.height - r.maxY, split.dividerThickness, r.height]
        }
        try! JSONSerialization.data(withJSONObject: layout).write(to: URL(fileURLWithPath: layoutPath), options: .atomic)
        say("ready")
    }
    @objc func hello(_ s: Any) { say("menu.hello") }
    @objc func save(_ s: Any) {
        let p = NSSavePanel()
        p.beginSheetModal(for: window) { say("save.closed", "\($0.rawValue) \(p.url?.lastPathComponent ?? "")") }
    }
    @objc func open(_ s: Any) {
        let p = NSOpenPanel()
        p.begin { say("open.closed", "\($0.rawValue)") }
    }
    @objc func press(_ s: Any) { say("button.pressed") }
    @objc func popped(_ s: NSPopUpButton) { say("popup.picked", s.titleOfSelectedItem ?? "") }
    @objc func slid(_ s: NSSlider) { say("slider.value", "\(Int(s.doubleValue))") }
    func controlTextDidChange(_ n: Notification) { say("field.text", (n.object as! NSTextField).stringValue) }
    func textDidChange(_ n: Notification) { say("text.changed") }
    func textViewDidChangeSelection(_ n: Notification) { say("text.selected", "\(text.selectedRange().location)+\(text.selectedRange().length)") }
    func splitViewDidResizeSubviews(_ n: Notification) { say("split.at", "\(Int((n.object as! NSSplitView).arrangedSubviews[0].frame.width))") }
    func applicationDidBecomeActive(_ n: Notification) { say("app.active") }
    func applicationDidResignActive(_ n: Notification) { say("app.inactive") }
    func windowDidBecomeKey(_ n: Notification) { say("window.key", (n.object as! NSWindow).title) }
    func windowDidResignKey(_ n: Notification) { say("window.notkey", (n.object as! NSWindow).title) }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let main = Main()
app.delegate = main
app.run()
