// macrdp viewer: an app of its own on this Mac for each remote app, so that
// it has its own name and icon in the Dock and the app switcher. It is this
// same program, told by its bundle which remote app it is.

#if os(macOS)
import AppKit
import ImageIO

enum RemoteAppBundle {
    static let argument = "--remote-app"
    static let key = "MacrdpRemoteApp"

    static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("macrdp Viewer/Remote Apps", isDirectory: true)
    }

    private static func clean(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: "/:\\").union(.controlCharacters)
        let t = s.components(separatedBy: bad).joined(separator: "-")
        return t.hasPrefix(".") || t.isEmpty ? "App" + t : t
    }

    static func identifier(_ c: RemoteAppConfig) -> String {
        let raw = "\(c.host).\(c.app)".map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") ? $0 : "-" }
        return "io.github.t0rr3sp3dr0.macrdp.app." + String(raw)
    }

    /// Makes or refreshes the bundle and returns where it is. icon: a PNG.
    static func make(_ config: RemoteAppConfig, icon: Data?) throws -> URL {
        let fm = FileManager.default
        let app = folder.appendingPathComponent(clean(config.host), isDirectory: true)
            .appendingPathComponent(clean(config.name) + ".app", isDirectory: true)
        let macOS = app.appendingPathComponent("Contents/MacOS"), resources = app.appendingPathComponent("Contents/Resources")
        try fm.createDirectory(at: macOS, withIntermediateDirectories: true)
        try fm.createDirectory(at: resources, withIntermediateDirectories: true)
        // The same program, but signed on its own: the viewer's signature is only good with the viewer's Info.plist.
        let alone = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/macrdp-app")
        guard let program = fm.fileExists(atPath: alone.path) ? alone : Bundle.main.executableURL else { throw CocoaError(.fileNoSuchFile) }
        let copy = macOS.appendingPathComponent("macrdp-app")
        if !fm.contentsEqual(atPath: program.path, andPath: copy.path) {
            try? fm.removeItem(at: copy)
            try Data(contentsOf: program, options: .alwaysMapped).write(to: copy)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: copy.path)
        }
        if let icon, let icns = icns(icon) { try icns.write(to: resources.appendingPathComponent("AppIcon.icns")) }
        var saved = config
        saved.password = nil
        let info: [String: Any] = [
            "CFBundleName": config.name,
            "CFBundleDisplayName": config.name,
            "CFBundleExecutable": "macrdp-app",
            "CFBundleIdentifier": identifier(config),
            "CFBundleIconFile": "AppIcon",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": Bundle.main.infoDictionary?["CFBundleShortVersionString"] ?? "0",
            "CFBundleVersion": Bundle.main.infoDictionary?["CFBundleVersion"] ?? "0",
            "CFBundleInfoDictionaryVersion": "6.0",
            "LSMinimumSystemVersion": "14.0",
            "NSHighResolutionCapable": true,
            "NSSupportsAutomaticGraphicsSwitching": true,
            "NSLocalNetworkUsageDescription": "\(config.name) runs on another Mac on your network.",
            "NSBonjourServices": ["_macrdp._tcp"],
            key: String(decoding: try JSONEncoder().encode(saved), as: UTF8.self),
        ]
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try plist.write(to: app.appendingPathComponent("Contents/Info.plist"))
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: app.path)
        return app
    }

    private static func icns(_ png: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let out = NSMutableData()
        let sides = [16, 32, 128, 256, 512]
        guard let d = CGImageDestinationCreateWithData(out, "com.apple.icns" as CFString, sides.count, nil) else { return nil }
        for side in sides {
            guard let c = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            c.interpolationQuality = .high
            c.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            if let small = c.makeImage() { CGImageDestinationAddImage(d, small, nil) }
        }
        return CGImageDestinationFinalize(d) ? out as Data : nil
    }

    /// Starts it, or brings it to the front when it runs already.
    static func launch(_ config: RemoteAppConfig, icon: Data?) throws {
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: identifier(config)).first {
            running.activate(options: [.activateAllWindows])
            return
        }
        let app = try make(config, icon: icon)
        let p = Process()
        p.executableURL = app.appendingPathComponent("Contents/MacOS/macrdp-app")
        p.arguments = [argument]
        let pipe = Pipe()
        p.standardInput = pipe
        try p.run()
        try pipe.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(config))
        try pipe.fileHandleForWriting.close()
    }

    /// When this process is a remote app: which one. nil in the viewer itself.
    static func current() -> RemoteAppConfig? {
        if CommandLine.arguments.contains("--open-app") {
            // For scripts: a RemoteAppConfig as JSON on stdin, as from the viewer's list.
            guard let c = try? JSONDecoder().decode(RemoteAppConfig.self, from: FileHandle.standardInput.readDataToEndOfFile()) else {
                print("no configuration on stdin")
                exit(2)
            }
            do { try launch(c, icon: nil) } catch {
                print(error.localizedDescription)
                exit(1)
            }
            exit(0)
        }
        if CommandLine.arguments.contains(argument) {
            return try? JSONDecoder().decode(RemoteAppConfig.self, from: FileHandle.standardInput.readDataToEndOfFile())
        }
        guard let saved = Bundle.main.object(forInfoDictionaryKey: key) as? String,
              var config = try? JSONDecoder().decode(RemoteAppConfig.self, from: Data(saved.utf8)) else { return nil }
        config.password = Keychain.password(for: config.account) ?? askPassword(config)
        return config
    }

    /// Opened from the Dock or Finder with no password kept.
    private static func askPassword(_ config: RemoteAppConfig) -> String? {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "\(config.name) runs on \(config.host)"
        a.informativeText = "Enter the password of \(config.user) on that Mac."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        a.accessoryView = field
        a.window.initialFirstResponder = field
        a.addButton(withTitle: "Open")
        a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { exit(0) }
        return field.stringValue
    }
}
#endif
