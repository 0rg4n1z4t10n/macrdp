// macrdp viewer: the pasteboard as it travels to and from the remote Mac:
// items, each a count of types, then type, length and bytes.

#if os(macOS)
import AppKit

enum Clipboard {
    static let limit = 12 << 20

    /// Files stay on their Mac, and promises can't be kept from afar.
    static func carries(_ type: String) -> Bool {
        let left = ["dyn.", "public.file-url", "NSFilenamesPboardType", "com.apple.finder.", "com.apple.pasteboard.promised",
                    "Apple files promise", "NSPromiseContentsPboardType", "com.apple.NSFilePromise"]
        return !left.contains { type.hasPrefix($0) }
    }

    static func pack(_ pb: NSPasteboard) -> Data? {
        let items = (pb.pasteboardItems ?? []).prefix(64)
        var total = 0
        var out = MessageWriter(0)
        out.u16(UInt16(items.count))
        for item in items {
            var kept: [(String, Data)] = []
            for type in item.types where carries(type.rawValue) {
                guard let d = item.data(forType: type), total + d.count <= limit else { continue }
                total += d.count
                kept.append((type.rawValue, d))
            }
            out.u16(UInt16(kept.count))
            for (type, d) in kept {
                out.str(type)
                out.u32(UInt32(d.count))
                out.raw(d)
            }
        }
        return total > 0 ? out.data.dropFirst(5) : nil
    }

    static func unpack(_ data: Data) -> [NSPasteboardItem] {
        var r = MessageReader(data)
        var items: [NSPasteboardItem] = []
        for _ in 0..<Int(r.u16()) where !r.bad {
            let item = NSPasteboardItem()
            for _ in 0..<Int(r.u16()) where !r.bad {
                let type = r.str()
                let bytes = Data(r.bytes(Int(r.u32())))
                if !r.bad, !type.isEmpty, carries(type) { item.setData(bytes, forType: NSPasteboard.PasteboardType(type)) }
            }
            if !item.types.isEmpty { items.append(item) }
        }
        return r.bad ? [] : items
    }
}
#endif
