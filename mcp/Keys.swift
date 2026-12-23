// macrdp-mcp: key names to the Mac's virtual key codes (a US keyboard's
// layout for the printable keys), and key combinations like "cmd+shift+t".

import Foundation

enum Keys {
    static let codes: [String: UInt16] = {
        var m: [String: UInt16] = [
            "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05, "z": 0x06, "x": 0x07, "c": 0x08,
            "v": 0x09, "b": 0x0B, "q": 0x0C, "w": 0x0D, "e": 0x0E, "r": 0x0F, "y": 0x10, "t": 0x11, "1": 0x12,
            "2": 0x13, "3": 0x14, "4": 0x15, "6": 0x16, "5": 0x17, "=": 0x18, "9": 0x19, "7": 0x1A, "-": 0x1B,
            "8": 0x1C, "0": 0x1D, "]": 0x1E, "o": 0x1F, "u": 0x20, "[": 0x21, "i": 0x22, "p": 0x23,
            "return": 0x24, "l": 0x25, "j": 0x26, "'": 0x27, "k": 0x28, ";": 0x29, "\\": 0x2A, ",": 0x2B,
            "/": 0x2C, "n": 0x2D, "m": 0x2E, ".": 0x2F, "tab": 0x30, "space": 0x31, "`": 0x32, "delete": 0x33,
            "escape": 0x35, "rightcommand": 0x36, "command": 0x37, "shift": 0x38, "capslock": 0x39,
            "option": 0x3A, "control": 0x3B, "rightshift": 0x3C, "rightoption": 0x3D, "rightcontrol": 0x3E,
            "fn": 0x3F, "f17": 0x40, "keypad.": 0x41, "keypad*": 0x43, "keypad+": 0x45, "keypadclear": 0x47,
            "volumeup": 0x48, "volumedown": 0x49, "mute": 0x4A, "keypad/": 0x4B, "keypadenter": 0x4C,
            "keypad-": 0x4E, "f18": 0x4F, "f19": 0x50, "keypad=": 0x51, "keypad0": 0x52, "keypad1": 0x53,
            "keypad2": 0x54, "keypad3": 0x55, "keypad4": 0x56, "keypad5": 0x57, "keypad6": 0x58,
            "keypad7": 0x59, "f20": 0x5A, "keypad8": 0x5B, "keypad9": 0x5C, "f5": 0x60, "f6": 0x61,
            "f7": 0x62, "f3": 0x63, "f8": 0x64, "f9": 0x65, "f11": 0x67, "f13": 0x69, "f16": 0x6A,
            "f14": 0x6B, "f10": 0x6D, "f12": 0x6F, "f15": 0x71, "help": 0x72, "home": 0x73, "pageup": 0x74,
            "forwarddelete": 0x75, "f4": 0x76, "end": 0x77, "f2": 0x78, "pagedown": 0x79, "f1": 0x7A,
            "left": 0x7B, "right": 0x7C, "down": 0x7D, "up": 0x7E,
        ]
        let aliases: [String: String] = [
            "cmd": "command", "meta": "command", "super": "command", "win": "command", "⌘": "command",
            "ctrl": "control", "ctl": "control", "⌃": "control", "alt": "option", "opt": "option", "⌥": "option",
            "⇧": "shift", "enter": "return", "↩": "return", "esc": "escape", "backspace": "delete",
            "bksp": "delete", "del": "forwarddelete", "fwddelete": "forwarddelete", "pgup": "pageup",
            "pgdn": "pagedown", "pgdown": "pagedown", "arrowleft": "left", "arrowright": "right",
            "arrowup": "up", "arrowdown": "down", "leftarrow": "left", "rightarrow": "right", "uparrow": "up",
            "downarrow": "down", "spacebar": "space", "caps": "capslock", "function": "fn", "minus": "-",
            "equal": "=", "equals": "=", "comma": ",", "period": ".", "dot": ".", "slash": "/",
            "backslash": "\\", "semicolon": ";", "quote": "'", "apostrophe": "'", "grave": "`",
            "backtick": "`", "leftbracket": "[", "rightbracket": "]", "rcmd": "rightcommand",
            "rshift": "rightshift", "ralt": "rightoption", "roption": "rightoption", "rctrl": "rightcontrol",
        ]
        for (a, b) in aliases { m[a] = m[b] }
        return m
    }()

    static let modifierNames: Set<String> = ["command", "shift", "option", "control", "fn", "rightcommand",
                                             "rightshift", "rightoption", "rightcontrol"]

    static let modifierCodes: Set<UInt16> = [0x36, 0x37, 0x38, 0x3A, 0x3B, 0x3C, 0x3D, 0x3E, 0x3F]

    /// Printable characters a US keyboard types with Shift.
    static let shifted: [Character: Character] = [
        "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
        "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/",
        "~": "`",
    ]

    static func normalize(_ name: String) -> String {
        let n = name.lowercased().replacingOccurrences(of: "_", with: "").replacingOccurrences(of: " ", with: "")
        return n.isEmpty ? name : n
    }

    static func code(_ name: String) -> UInt16? {
        if name.count == 1, let c = codes[name.lowercased()] { return c }
        return codes[normalize(name)]
    }

    /// One combination ("cmd+shift+t", "ctrl+-", "plus"): its key codes, modifiers first.
    static func combo(_ s: String) throws -> [UInt16] {
        var parts = s.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        // "cmd++" ends in an empty part: the + key.
        if parts.count >= 2, parts.last == "", parts[parts.count - 2] == "" {
            parts.removeLast(2)
            parts.append("+")
        }
        var out: [UInt16] = []
        for p in parts where !p.isEmpty {
            if p == "+" || normalize(p) == "plus" {
                out.append(codes["shift"]!)
                out.append(codes["="]!)
                continue
            }
            if p.count == 1, let base = shifted[Character(p)] {
                out.append(codes["shift"]!)
                out.append(codes[String(base)]!)
                continue
            }
            if p.count == 1, p.first!.isUppercase, let c = codes[p.lowercased()] {
                out.append(codes["shift"]!)
                out.append(c)
                continue
            }
            guard let c = code(p) else { throw ToolError("Unknown key \"\(p)\". Use names like cmd, shift, option, ctrl, return, tab, escape, space, delete, up, f5, or a single character.") }
            out.append(c)
        }
        guard !out.isEmpty else { throw ToolError("Give at least one key.") }
        // No key twice (shift+A).
        var seen = Set<UInt16>()
        return out.filter { seen.insert($0).inserted }
    }

    /// The combinations in a "keys" argument: a string ("cmd+c", or several
    /// separated by spaces or commas) or an array of them.
    static func combos(_ v: Any?) throws -> [[UInt16]] {
        var list: [String] = []
        if let s = v as? String {
            list = s.split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init)
            if list.isEmpty, s.contains(" ") { list = ["space"] }
        } else if let a = v as? [Any] {
            list = a.compactMap { $0 as? String }
        }
        guard !list.isEmpty else { throw ToolError("Give keys, like \"cmd+c\" or [\"cmd+a\", \"delete\"].") }
        return try list.map { try combo($0) }
    }

    /// A character typed as key presses on a US keyboard: (shift, code).
    static func keystroke(_ ch: Character) -> (Bool, UInt16)? {
        if ch == "\n" || ch == "\r" { return (false, codes["return"]!) }
        if ch == "\t" { return (false, codes["tab"]!) }
        if ch == " " { return (false, codes["space"]!) }
        if let base = shifted[ch] { return (true, codes[String(base)]!) }
        let s = String(ch)
        if ch.isUppercase, let c = codes[s.lowercased()], s.count == 1 { return (true, c) }
        if s.count == 1, let c = codes[s], !modifierNames.contains(s) { return (false, c) }
        return nil
    }
}
