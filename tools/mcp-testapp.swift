// A window for CI to test macrdp-mcp against: a button, a text field and a
// pad that reports every mouse event. Each thing that happens is written to
// /tmp/macrdp-mcp-testapp.log, one line each, for the test to read.

import AppKit

let logURL = URL(fileURLWithPath: "/tmp/macrdp-mcp-testapp.log")
FileManager.default.createFile(atPath: logURL.path, contents: nil)
let logHandle = try! FileHandle(forWritingTo: logURL)

func record(_ s: String) {
    logHandle.seekToEndOfFile()
    logHandle.write((s + "\n").data(using: .utf8)!)
    try? logHandle.synchronize()
}

func flags(_ f: NSEvent.ModifierFlags) -> String {
    var out: [String] = []
    if f.contains(.command) { out.append("cmd") }
    if f.contains(.shift) { out.append("shift") }
    if f.contains(.option) { out.append("option") }
    if f.contains(.control) { out.append("ctrl") }
    return out.joined(separator: "+")
}

final class Pad: NSView {
    var drags = 0
    var scrolled: CGFloat = 0
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSColor(calibratedRed: 0.85, green: 0.92, blue: 1, alpha: 1).setFill()
        bounds.fill()
        let s = "PAD AREA" as NSString
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 26), .foregroundColor: NSColor.black]
        let size = s.size(withAttributes: attrs)
        s.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2), withAttributes: attrs)
    }
    func at(_ e: NSEvent) -> String {
        let p = convert(e.locationInWindow, from: nil)
        return "\(Int(p.x)) \(Int(bounds.height - p.y))"
    }
    override func mouseDown(with e: NSEvent) { window?.makeFirstResponder(self); drags = 0; record("down \(e.clickCount) \(flags(e.modifierFlags)) \(at(e))") }
    override func mouseDragged(with e: NSEvent) { drags += 1 }
    override func mouseUp(with e: NSEvent) { record("up \(drags) \(at(e))") }
    override func rightMouseDown(with e: NSEvent) { record("right \(at(e))") }
    override func otherMouseDown(with e: NSEvent) { record("other \(e.buttonNumber)") }
    override func scrollWheel(with e: NSEvent) {
        scrolled += e.scrollingDeltaY
        record("scroll \(Int(scrolled))")
    }
}

final class Controller: NSObject, NSApplicationDelegate, NSTextFieldDelegate {
    var window: NSWindow!
    let status = NSTextField(labelWithString: "Ready")
    let field = NSTextField(string: "")
    var presses = 0

    func applicationDidFinishLaunching(_ n: Notification) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 460),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "macrdp MCP test"
        let v = window.contentView!
        let title = NSTextField(labelWithString: "macrdp MCP test")
        title.font = .boldSystemFont(ofSize: 24)
        title.frame = NSRect(x: 20, y: 400, width: 600, height: 34)
        status.font = .systemFont(ofSize: 22)
        status.frame = NSRect(x: 20, y: 360, width: 600, height: 30)
        let button = NSButton(title: "Press me", target: self, action: #selector(pressed))
        button.font = .systemFont(ofSize: 20)
        button.frame = NSRect(x: 20, y: 300, width: 200, height: 44)
        button.bezelStyle = .rounded
        field.frame = NSRect(x: 240, y: 306, width: 380, height: 32)
        field.font = .systemFont(ofSize: 20)
        field.placeholderString = "Type here"
        field.delegate = self
        field.setAccessibilityIdentifier("input")
        let pad = Pad(frame: NSRect(x: 20, y: 20, width: 600, height: 260))
        for x in [title, status, button, field, pad] as [NSView] { v.addSubview(x) }
        window.setFrameTopLeftPoint(NSPoint(x: 60, y: (NSScreen.main?.frame.height ?? 800) - 60))
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { e in
            record("key \(e.type == .keyDown ? "down" : "flags") \(e.keyCode) chars=\(e.type == .keyDown ? (e.characters ?? "nil").unicodeScalars.map { String($0.value, radix: 16) }.joined(separator: ",") : "") \(flags(e.modifierFlags))")
            return e
        }
        record("ready")
    }

    @objc func pressed() {
        presses += 1
        status.stringValue = "Pressed \(presses)"
        record("button \(presses)")
    }

    func controlTextDidChange(_ n: Notification) { record("text \(field.stringValue)") }

    func applicationShouldTerminateAfterLastWindowClosed(_ a: NSApplication) -> Bool { true }
}

let app = NSApplication.shared
// An Edit menu, so Command-A, C, V and Z work in the text field as in any app.
let mainMenu = NSMenu()
let editItem = NSMenuItem()
let edit = NSMenu(title: "Edit")
edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
editItem.submenu = edit
mainMenu.addItem(NSMenuItem())
mainMenu.addItem(editItem)
app.mainMenu = mainMenu
let controller = Controller()
app.delegate = controller
app.setActivationPolicy(.regular)
app.run()
