// CI diagnostic: which way of posting key events types text on this Mac?
// Each variant types one letter; the test app's log shows which arrived.
import CoreGraphics
import Foundation

func post(_ source: CGEventSource?, _ code: CGKeyCode, unicode: String? = nil, tap: CGEventTapLocation = .cghidEventTap) {
    for down in [true, false] {
        guard let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { print("no event"); continue }
        if let u = unicode { let chars = Array(u.utf16); e.keyboardSetUnicodeString(stringLength: chars.count, unicodeString: chars) }
        e.post(tap: tap)
        usleep(20000)
    }
    usleep(150000)
}

let hid = CGEventSource(stateID: .hidSystemState)
print("keyprobe: HID source keyboard type \(hid?.keyboardType ?? 999)")
post(hid, 0x0C) // q
let typed = CGEventSource(stateID: .hidSystemState)
typed?.keyboardType = 40
post(typed, 0x0D) // w
post(CGEventSource(stateID: .combinedSessionState), 0x0E) // e
post(nil, 0x0F) // r
post(hid, 0x11, unicode: "t") // t
post(hid, 0x10, tap: .cgSessionEventTap) // y
print("keyprobe: done")
