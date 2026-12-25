// macrdp viewer on the Mac: what the trackpad or Magic Mouse did, from the
// events macOS makes of it. Pinches, turns and page swipes come to the window.
// The Dock takes the swipes for Spaces and Mission Control, unless an event
// tap takes them first, which needs Accessibility.

#if os(macOS)
import AppKit

extension NSEvent.Phase {
    var sent: Int {
        if contains(.began) { return 1 }
        if contains(.changed) { return 2 }
        if contains(.ended) { return 3 }
        if contains(.cancelled) { return 4 }
        if contains(.mayBegin) { return 5 }
        return 0
    }

    var sentMomentum: Int {
        if contains(.began) { return 1 }
        if contains(.changed) { return 2 }
        if contains(.ended) || contains(.cancelled) { return 3 }
        return 0
    }
}

extension RemoteGesture {
    init?(_ e: NSEvent) {
        switch e.type {
        case .magnify:
            self.init(Self.magnify, phase: e.phase.sent, value: Double(e.magnification))
        case .rotate:
            self.init(Self.rotate, phase: e.phase.sent, value: Double(e.rotation))
        case .smartMagnify:
            self.init(Self.smartMagnify)
        case .swipe:
            self.init(Self.pageSwipe, x: Double(e.deltaX), y: Double(e.deltaY))
        case .quickLook:
            self.init(Self.lookUp)
        case .pressure:
            self.init(Self.pressure, phase: e.phase.sent, value: Double(e.pressure), x: Double(e.stage), y: Double(e.stageTransition))
        default:
            return nil
        }
    }

    private static var pressedTo = 0
    private static var lookedUp: TimeInterval = 0

    /// What to send for an event. Apps on the remote Mac see only a click in a
    /// posted force click, so it is sent as Look Up too.
    static func from(_ e: NSEvent) -> [RemoteGesture] {
        guard let g = RemoteGesture(e) else { return [] }
        let again = e.timestamp - lookedUp < 1
        if e.type == .quickLook {
            lookedUp = e.timestamp
            return again ? [] : [g]
        }
        guard e.type == .pressure else { return [g] }
        let forced = e.stage >= 2 && pressedTo < 2
        pressedTo = e.stage
        guard forced, !again, UserDefaults.standard.object(forKey: "com.apple.trackpad.forceClick") as? Bool ?? true else { return [g] }
        lookedUp = e.timestamp
        return [g, RemoteGesture(lookUp)]
    }
}

enum SwipesFor: Int, CaseIterable, Identifiable {
    case remoteInFullScreen = 0, remote, thisMac
    static let key = "swipesFor"

    static var chosen: SwipesFor { SwipesFor(rawValue: UserDefaults.standard.integer(forKey: key)) ?? .remoteInFullScreen }

    var id: Int { rawValue }
    var label: String {
        switch self {
        case .remoteInFullScreen: return "The remote Mac, in full screen"
        case .remote: return "The remote Mac"
        case .thisMac: return "This Mac"
        }
    }
}

final class SwipeTap {
    /// Whether the remote Mac is to have a swipe that begins now.
    private let wanted: () -> Bool
    private let send: (RemoteGesture) -> Void
    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    private var taking = false

    init?(wanted: @escaping () -> Bool, send: @escaping (RemoteGesture) -> Void) {
        self.wanted = wanted
        self.send = send
        let mask = CGEventMask(1 << 29 | 1 << 30)
        port = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: { _, type, event, me in
            guard let me else { return Unmanaged.passUnretained(event) }
            let tap = Unmanaged<SwipeTap>.fromOpaque(me).takeUnretainedValue()
            return tap.take(type, event) ? nil : Unmanaged.passUnretained(event)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque())
        guard let port else { return nil }
        source = CFMachPortCreateRunLoopSource(nil, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    func stop() {
        if let port { CFMachPortInvalidate(port) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        port = nil
        source = nil
    }

    deinit { stop() }

    static var allowed: Bool { AXIsProcessTrusted() }

    static func ask() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }

    private func take(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            return false
        }
        guard let g = DockSwipe.read(event) else { return false }
        if g.phase != 2, g.phase != 3, g.phase != 4 { taking = wanted() }
        guard taking else { return false }
        send(g)
        guard g.phase == 3 || g.phase == 4 else { return true }
        taking = false
        return !DockSwipe.empty(event)
    }
}

/// A Dock swipe's event, by its fields or else by the HID event attached to it.
enum DockSwipe {
    private static let hid = 23

    private typealias Copy = @convention(c) (CGEvent) -> Unmanaged<CFTypeRef>?
    private typealias Kind = @convention(c) (CFTypeRef) -> UInt32
    private typealias Integer = @convention(c) (CFTypeRef, UInt32) -> CFIndex
    private typealias Double_ = @convention(c) (CFTypeRef, UInt32) -> Double
    private typealias Child = @convention(c) (CFTypeRef, UInt32) -> Unmanaged<CFTypeRef>?

    private typealias Create = @convention(c) (CFAllocator?, UInt32, UInt64, UInt32) -> Unmanaged<CFTypeRef>?
    private typealias SetInteger = @convention(c) (CFTypeRef, UInt32, CFIndex) -> Void
    private typealias Attach = @convention(c) (CGEvent, CFTypeRef) -> Void

    private static func symbol<T>(_ library: String, _ name: String, _ type: T.Type) -> T? {
        guard let l = dlopen(library, RTLD_LAZY), let s = dlsym(l, name) else { return nil }
        return unsafeBitCast(s, to: type)
    }
    private static let iokit = "/System/Library/Frameworks/IOKit.framework/IOKit"
    private static let skylight = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"
    private static let copy = symbol(skylight, "SLEventCopyIOHIDEvent", Copy.self)
    private static let attach = symbol(skylight, "SLEventSetIOHIDEvent", Attach.self)
    private static let create = symbol(iokit, "IOHIDEventCreate", Create.self)
    private static let setInteger = symbol(iokit, "IOHIDEventSetIntegerValue", SetInteger.self)
    private static let kind = symbol(iokit, "IOHIDEventGetType", Kind.self)
    private static let integer = symbol(iokit, "IOHIDEventGetIntegerValue", Integer.self)
    private static let float = symbol(iokit, "IOHIDEventGetFloatValue", Double_.self)
    private static let options = symbol(iokit, "IOHIDEventGetEventFlags", Kind.self)
    private static let child = symbol(iokit, "IOHIDEventGetEvent", Child.self)

    private static func phase(_ bits: Int) -> Int {
        switch bits {
        case 1: return 1
        case 2: return 2
        case 4: return 3
        case 8: return 4
        case 128: return 5
        default: return 0
        }
    }

    private static let fromMacOS27 = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27
    /// The Dock goes to the next space when the number rises, and from macOS 27 when it falls.
    private static let sideways: Double = fromMacOS27 ? -1 : 1

    /// macOS 27 wants to see the end of a swipe that was taken: one that went nowhere.
    static func empty(_ e: CGEvent) -> Bool {
        guard fromMacOS27, let create, let attach, let setInteger,
              let h = create(nil, UInt32(hid), clock_gettime_nsec_np(CLOCK_UPTIME_RAW), 8 << 24)?.takeRetainedValue() else { return false }
        let motion = e.getIntegerValueField(CGEventField(rawValue: 123)!)
        setInteger(h, UInt32(hid) << 16 | 1, CFIndex(motion == 0 ? 1 : motion))
        setInteger(h, UInt32(hid) << 16 | 5, 3)
        attach(e, h)
        for f: UInt32 in [124, 129, 130] { e.setDoubleValueField(CGEventField(rawValue: f)!, value: 0) }
        e.setIntegerValueField(CGEventField(rawValue: 132)!, value: 8)
        return true
    }

    static func read(_ e: CGEvent) -> RemoteGesture? {
        guard var g = raw(e) else { return nil }
        if g.kind == RemoteGesture.dock { (g.value, g.x) = (g.value * sideways, g.x * sideways) }
        return g
    }

    private static func raw(_ e: CGEvent) -> RemoteGesture? {
        fromMacOS27 ? byHID(e) ?? byFields(e) : byFields(e) ?? byHID(e)
    }

    private static func byFields(_ e: CGEvent) -> RemoteGesture? {
        guard e.getIntegerValueField(CGEventField(rawValue: 110)!) == hid else { return nil }
        let motion = e.getIntegerValueField(CGEventField(rawValue: 123)!)
        guard (1...Int64(RemoteGesture.dockMotions)).contains(motion) else { return nil }
        return RemoteGesture(RemoteGesture.dock + UInt8(motion - 1), phase: phase(Int(e.getIntegerValueField(CGEventField(rawValue: 132)!))),
                             value: e.getDoubleValueField(CGEventField(rawValue: 124)!), x: e.getDoubleValueField(CGEventField(rawValue: 129)!),
                             y: e.getDoubleValueField(CGEventField(rawValue: 130)!))
    }

    private static func byHID(_ e: CGEvent) -> RemoteGesture? {
        guard let copy, let kind, let integer, let float, let options, let child, let h = copy(e)?.takeRetainedValue(),
              kind(h) == UInt32(hid) else { return nil }
        let base = UInt32(hid) << 16
        let motion = integer(h, base | 1)
        guard (1...RemoteGesture.dockMotions).contains(motion) else { return nil }
        var g = RemoteGesture(RemoteGesture.dock + UInt8(motion - 1), phase: phase(Int(options(h) >> 24 & 0xff)), value: float(h, base | 2))
        if let v = child(h, 9)?.takeUnretainedValue() {
            (g.x, g.y) = (float(v, 9 << 16), float(v, 9 << 16 | 1))
        }
        return g
    }
}
#endif
