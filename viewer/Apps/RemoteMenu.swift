// macrdp viewer: the remote app's menu bar, as this app's own. Titles, marks
// and shortcuts are read from the remote app; picking an item picks it there.

#if os(macOS)
import AppKit

final class RemoteMenu: NSObject, NSMenuDelegate {
    private let session: RemoteAppSession
    private let pid: Int
    private let bar = NSMenu()
    private var refreshing = false
    private var paths: [ObjectIdentifier: String] = [:]

    init(session: RemoteAppSession, pid: Int, name: String) {
        self.session = session
        self.pid = pid
        super.init()
        let first = NSMenuItem(title: name, action: nil, keyEquivalent: "")
        first.submenu = NSMenu(title: name)
        bar.addItem(first)
        NSApp.mainMenu = bar
        load(attempts: 10)
    }

    /// The whole bar. An app that has just started may have none yet.
    func load(attempts: Int = 1) {
        guard !refreshing else { return }
        refreshing = true
        session.request("menu", ["pid": pid, "depth": 5]) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.refreshing = false
                if case .success(let (json, _)) = result, let items = json["items"] as? [[String: Any]], items.count > 1 {
                    self.build(items)
                } else if attempts > 1 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.load(attempts: attempts - 1) }
                }
            }
        }
    }

    private func build(_ items: [[String: Any]]) {
        // The first is the Apple menu, which is this Mac's own.
        let menus = items.dropFirst()
        for (i, item) in menus.enumerated() {
            let title = item["title"] as? String ?? ""
            let place: NSMenuItem
            if i < bar.numberOfItems { place = bar.item(at: i)! } else {
                place = NSMenuItem()
                bar.addItem(place)
            }
            place.title = title
            let menu = place.submenu ?? NSMenu()
            menu.title = title
            place.submenu = menu
            fill(menu, item)
        }
        while bar.numberOfItems > menus.count, bar.numberOfItems > 1 { bar.removeItem(at: bar.numberOfItems - 1) }
    }

    private func fill(_ menu: NSMenu, _ from: [String: Any]) {
        menu.autoenablesItems = false
        menu.delegate = self
        paths[ObjectIdentifier(menu)] = from["path"] as? String ?? ""
        menu.removeAllItems()
        for item in from["items"] as? [[String: Any]] ?? [] { menu.addItem(entry(item)) }
    }

    private func entry(_ item: [String: Any]) -> NSMenuItem {
        let title = item["title"] as? String ?? ""
        if title.isEmpty && item["submenu"] == nil { return .separator() }
        let (key, modifiers) = Self.shortcut(item)
        let i = NSMenuItem(title: title, action: #selector(pick(_:)), keyEquivalent: key)
        i.keyEquivalentModifierMask = modifiers
        i.target = self
        i.isEnabled = item["enabled"] as? Bool ?? true
        i.representedObject = item["path"]
        switch item["mark"] as? String {
        case nil, "": i.state = .off
        case "-", "•", "◆": i.state = .mixed
        default: i.state = .on
        }
        if item["submenu"] != nil {
            let sub = NSMenu(title: title)
            i.action = nil
            i.submenu = sub
            fill(sub, item)
        }
        return i
    }

    /// AXMenuItemCmdModifiers: 1 shift, 2 option, 4 control, 8 without command.
    static func shortcut(_ item: [String: Any]) -> (String, NSEvent.ModifierFlags) {
        var key = (item["char"] as? String ?? "").lowercased()
        if key.isEmpty, let code = item["key"] as? Int, let c = special[code], let u = UnicodeScalar(c) { key = String(Character(u)) }
        guard !key.isEmpty else { return ("", []) }
        let m = item["modifiers"] as? Int ?? 0
        var flags: NSEvent.ModifierFlags = m & 8 == 0 ? [.command] : []
        if m & 1 != 0 { flags.insert(.shift) }
        if m & 2 != 0 { flags.insert(.option) }
        if m & 4 != 0 { flags.insert(.control) }
        return (key, flags)
    }

    private static let special: [Int: Int] = [
        0x24: 0x0D, 0x30: 0x09, 0x33: 0x08, 0x35: 0x1B, 0x7B: NSLeftArrowFunctionKey, 0x7C: NSRightArrowFunctionKey,
        0x7D: NSDownArrowFunctionKey, 0x7E: NSUpArrowFunctionKey, 0x75: NSDeleteFunctionKey, 0x73: NSHomeFunctionKey,
        0x77: NSEndFunctionKey, 0x74: NSPageUpFunctionKey, 0x79: NSPageDownFunctionKey, 0x7A: NSF1FunctionKey,
        0x78: NSF2FunctionKey, 0x63: NSF3FunctionKey, 0x76: NSF4FunctionKey, 0x60: NSF5FunctionKey, 0x61: NSF6FunctionKey,
        0x62: NSF7FunctionKey, 0x64: NSF8FunctionKey, 0x65: NSF9FunctionKey, 0x6D: NSF10FunctionKey, 0x67: NSF11FunctionKey,
        0x6F: NSF12FunctionKey,
    ]

    private var chosen: NSMenuItem?
    @objc private func picked(_ sender: Any?) {
        if let i = chosen { pick(i) }
        chosen = nil
    }

    @objc private func pick(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        session.request("menu.press", ["pid": pid, "path": path, "title": sender.title]) { [weak self] result in
            if case .failure = result { DispatchQueue.main.async { NSSound.beep(); self?.load() } }
        }
    }

    /// What is in a menu, and what can be picked, changes with what the app
    /// shows: read it as it opens, and show what was there if that takes long.
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let path = paths[ObjectIdentifier(menu)], !path.isEmpty else { return }
        let done = DispatchSemaphore(value: 0)
        var fresh: [[String: Any]]?
        session.request("menu", ["pid": pid, "path": path, "depth": 5]) { result in
            if case .success(let (json, _)) = result { fresh = json["items"] as? [[String: Any]] }
            done.signal()
        }
        guard done.wait(timeout: .now() + 0.25) == .success, let fresh, !fresh.isEmpty else { return }
        fill(menu, ["path": path, "items": fresh])
    }

    /// A shortcut goes to the remote app as a key, from its window. With no
    /// window open there is none to send it, so the menu takes it.
    func menuHasKeyEquivalent(_ menu: NSMenu, for event: NSEvent, target: AutoreleasingUnsafeMutablePointer<AnyObject?>,
                              action: UnsafeMutablePointer<Selector?>) -> Bool {
        guard !(NSApp.keyWindow is RemoteWindow) else { return false }
        let wanted = event.modifierFlags.intersection([.command, .option, .control, .shift])
        for item in menu.items where item.isEnabled && item.submenu == nil && !item.keyEquivalent.isEmpty {
            if item.keyEquivalent == event.charactersIgnoringModifiers?.lowercased(), item.keyEquivalentModifierMask == wanted {
                target.pointee = self
                action.pointee = #selector(picked(_:))
                chosen = item
                return true
            }
        }
        return false
    }
}
#endif
