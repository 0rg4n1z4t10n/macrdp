// macrdp viewer: USB HID key usages (what iPhone and iPad keyboards report)
// to the Mac's virtual key codes.

public enum KeyMap {
    public static func macKeyCode(hidUsage u: Int) -> UInt16? {
        switch u {
        case 4...29: // a to z
            let letters: [UInt16] = [0x00, 0x0B, 0x08, 0x02, 0x0E, 0x03, 0x05, 0x04, 0x22, 0x26, 0x28, 0x25, 0x2E,
                                     0x2D, 0x1F, 0x23, 0x0C, 0x0F, 0x01, 0x11, 0x20, 0x09, 0x0D, 0x07, 0x10, 0x06]
            return letters[u - 4]
        case 30...39: // 1 to 9, 0
            let digits: [UInt16] = [0x12, 0x13, 0x14, 0x15, 0x17, 0x16, 0x1A, 0x1C, 0x19, 0x1D]
            return digits[u - 30]
        case 40: return 0x24 // return
        case 41: return 0x35 // escape
        case 42: return 0x33 // delete (backspace)
        case 43: return 0x30 // tab
        case 44: return 0x31 // space
        case 45: return 0x1B // -
        case 46: return 0x18 // =
        case 47: return 0x21 // [
        case 48: return 0x1E // ]
        case 49, 50: return 0x2A // \
        case 51: return 0x29 // ;
        case 52: return 0x27 // '
        case 53: return 0x32 // `
        case 54: return 0x2B // ,
        case 55: return 0x2F // .
        case 56: return 0x2C // /
        case 57: return 0x39 // caps lock
        case 58...69: // F1 to F12
            let f: [UInt16] = [0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D, 0x67, 0x6F]
            return f[u - 58]
        case 74: return 0x73 // home
        case 75: return 0x74 // page up
        case 76: return 0x75 // forward delete
        case 77: return 0x77 // end
        case 78: return 0x79 // page down
        case 79: return 0x7C // right
        case 80: return 0x7B // left
        case 81: return 0x7D // down
        case 82: return 0x7E // up
        case 84: return 0x4B // keypad /
        case 85: return 0x43 // keypad *
        case 86: return 0x4E // keypad -
        case 87: return 0x45 // keypad +
        case 88: return 0x4C // keypad enter
        case 89...97: // keypad 1 to 9
            let k: [UInt16] = [0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5B, 0x5C]
            return k[u - 89]
        case 98: return 0x52 // keypad 0
        case 99: return 0x41 // keypad .
        case 100: return 0x0A // ISO section key
        case 103: return 0x51 // keypad =
        case 104: return 0x69 // F13
        case 105: return 0x6B // F14
        case 106: return 0x71 // F15
        case 224: return 0x3B // left control
        case 225: return 0x38 // left shift
        case 226: return 0x3A // left option
        case 227: return 0x37 // left command
        case 228: return 0x3E // right control
        case 229: return 0x3C // right shift
        case 230: return 0x3D // right option
        case 231: return 0x36 // right command
        default: return nil
        }
    }

    public static let returnKey: UInt16 = 0x24
    public static let tabKey: UInt16 = 0x30
    public static let deleteKey: UInt16 = 0x33
    public static let escapeKey: UInt16 = 0x35
}
