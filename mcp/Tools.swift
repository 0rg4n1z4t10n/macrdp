// macrdp-mcp: the tools an agent gets.

import CoreGraphics
import Foundation
import Network

struct Tool {
    var name: String
    var description: String
    var properties: [String: JSONObject]
    var required: [String] = []
    var readOnly = false
    var run: (JSONObject) async throws -> ToolResult

    var definition: JSONObject {
        var d: JSONObject = [
            "name": name, "description": description,
            "inputSchema": ["type": "object", "properties": properties, "required": required] as JSONObject,
        ]
        if readOnly { d["annotations"] = ["readOnlyHint": true] }
        return d
    }
}

private func p(_ type: String, _ description: String, values: [String]? = nil) -> JSONObject {
    var o: JSONObject = ["type": type, "description": description]
    if let values { o["enum"] = values }
    return o
}

private let regionProp: JSONObject = [
    "type": "object", "description": "Only this part of the display: x, y, width, height (in `space`'s coordinates).",
    "properties": ["x": ["type": "number"], "y": ["type": "number"], "width": ["type": "number"], "height": ["type": "number"]],
]

final class Tools {
    private let lock = NSLock()
    private var sessions: [String: AgentSession] = [:]
    private var found: [String: FoundHost] = [:]
    private var counter = 0

    private(set) var all: [Tool] = []

    static let defaultMaxWidth = 1280
    static let defaultMaxHeight = 800

    init() { all = makeTools() }

    var list: [JSONObject] { all.map(\.definition) }

    func call(_ name: String, _ args: JSONObject) async -> ToolResult {
        guard let tool = all.first(where: { $0.name == name }) else { return .error("There is no tool \(name).") }
        do {
            return try await tool.run(args)
        } catch {
            return .error("\(error)")
        }
    }

    func closeAll() {
        for s in lock.locked({ Array(sessions.values) }) { s.stop() }
    }

    // MARK: Sessions, displays, coordinates

    private func session(_ a: JSONObject) throws -> AgentSession {
        let all = lock.locked { sessions }
        if let name = a.string("session") {
            guard let s = all[name] else {
                throw ToolError("No session \(name). Open ones: \(all.keys.sorted().joined(separator: ", ").isEmpty ? "none" : all.keys.sorted().joined(separator: ", ")).")
            }
            return s
        }
        if all.count == 1 { return all.values.first! }
        if all.isEmpty { throw ToolError("Not connected: call connect first (list_hosts finds Macs running macrdp).") }
        throw ToolError("Several sessions are open (\(all.keys.sorted().joined(separator: ", "))): say which with session.")
    }

    private func display(_ s: AgentSession, _ a: JSONObject) async throws -> DisplayInfo {
        var list = s.displays
        if list.isEmpty { list = try await s.refreshDisplays() }
        if let id = a.int("display") {
            if let d = list.first(where: { Int($0.id) == id }) { return d }
            // A display may have come or gone.
            list = (try? await s.refreshDisplays()) ?? list
            if let d = list.first(where: { Int($0.id) == id }) { return d }
            throw ToolError("No display \(id). Displays: \(list.map { String($0.id) }.joined(separator: ", ")).")
        }
        guard let d = list.first(where: { $0.streamed }) ?? list.first(where: { $0.main }) ?? list.first else {
            throw ToolError("The Mac reports no display.")
        }
        return d
    }

    /// x, y as the agent gave them, to the display's own points.
    private func point(_ s: AgentSession, _ a: JSONObject, _ d: DisplayInfo, x xKey: String = "x", y yKey: String = "y",
                       space: String? = nil) throws -> (DisplayInfo, CGPoint) {
        guard let x = a.double(xKey), let y = a.double(yKey) else { throw ToolError("Give \(xKey) and \(yKey).") }
        return try convert(s, x, y, d, space: space ?? a.string("space"))
    }

    private func convert(_ s: AgentSession, _ x: Double, _ y: Double, _ d: DisplayInfo, space: String?) throws -> (DisplayInfo, CGPoint) {
        switch space ?? "screenshot" {
        case "global":
            let g = CGPoint(x: x, y: y)
            let target = s.displays.first { $0.frame.contains(g) } ?? d
            return (target, CGPoint(x: x - target.frame.minX, y: y - target.frame.minY))
        case "points":
            return (d, CGPoint(x: x, y: y))
        case "screenshot":
            guard let m = s.mapping(d.id), m.imageWidth > 0, m.imageHeight > 0 else {
                // No screenshot of this display yet: its points.
                return (d, CGPoint(x: x, y: y))
            }
            return (d, CGPoint(x: m.rect.minX + x * m.rect.width / Double(m.imageWidth),
                               y: m.rect.minY + y * m.rect.height / Double(m.imageHeight)))
        default:
            throw ToolError("space is screenshot, points or global.")
        }
    }

    private func region(_ s: AgentSession, _ a: JSONObject, _ d: DisplayInfo) throws -> CGRect? {
        guard let r = a.object("region") else { return nil }
        guard let w = r.double("width"), let h = r.double("height"), w > 0, h > 0 else {
            throw ToolError("region needs x, y, width and height.")
        }
        let space = a.string("space")
        let (_, p0) = try convert(s, r.double("x") ?? 0, r.double("y") ?? 0, d, space: space)
        let (_, p1) = try convert(s, (r.double("x") ?? 0) + w, (r.double("y") ?? 0) + h, d, space: space)
        return CGRect(x: p0.x, y: p0.y, width: p1.x - p0.x, height: p1.y - p0.y)
    }

    private func describe(_ d: DisplayInfo) -> String {
        var tags: [String] = []
        if d.main { tags.append("main") }
        if d.streamed { tags.append("streamed") }
        return "display \(d.id)" + (tags.isEmpty ? "" : " (\(tags.joined(separator: ", ")))")
            + ": \(fmt(d.frame.width))x\(fmt(d.frame.height)) points at \(fmt(d.frame.minX)),\(fmt(d.frame.minY)), \(d.pixelWidth)x\(d.pixelHeight) pixels"
    }

    // MARK: Screenshots

    private func takeScreenshot(_ s: AgentSession, _ a: JSONObject) async throws -> ToolResult {
        let d = try await display(s, a)
        let rect = try region(s, a, d) ?? CGRect(x: 0, y: 0, width: d.frame.width, height: d.frame.height)
        let format = (a.string("format") ?? "png").lowercased() == "png" ? "png" : "jpeg"
        let nativeW = max(1, Int((rect.width * d.scale).rounded())), nativeH = max(1, Int((rect.height * d.scale).rounded()))
        var size = (nativeW, nativeH)
        if a.bool("full_resolution") != true {
            size = Images.fit(width: nativeW, height: nativeH,
                              maxWidth: a.int("max_width") ?? Self.defaultMaxWidth, maxHeight: a.int("max_height") ?? Self.defaultMaxHeight)
        }
        let shot = try await s.screenshot(display: d.id, rect: rect, outWidth: size.0, outHeight: size.1,
                                          cursor: a.bool("cursor") ?? true, format: format,
                                          quality: a.double("quality") ?? 0.85)
        s.setMapping(ShotMapping(display: shot.display, rect: shot.rect, imageWidth: shot.width, imageHeight: shot.height))
        var r = ToolResult()
        let scale = shot.rect.width / Double(max(shot.width, 1))
        var text = "Screenshot of \(describe(d)). The image is \(shot.width)x\(shot.height) and covers points \(fmt(shot.rect.minX)),\(fmt(shot.rect.minY)) to \(fmt(shot.rect.maxX)),\(fmt(shot.rect.maxY)) of that display (1 image pixel = \(String(format: "%.3g", scale)) points). Pointer tools take this image's pixel coordinates until the next screenshot of this display."
        if !shot.lossless { text += " (From the video stream: macrdp on that Mac is too old for lossless screenshots.)" }
        if let path = a.string("save_to") {
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try shot.data.write(to: url)
            text += " Saved to \(url.path)."
            r.addText(text)
            if a.bool("return_image") == true { r.addImage(shot.data, mime: shot.mime) }
            return r
        }
        r.addText(text)
        r.addImage(shot.data, mime: shot.mime)
        return r
    }

    /// After an action: optionally wait for the screen to settle and look.
    private func after(_ s: AgentSession, _ a: JSONObject, _ d: DisplayInfo, _ message: String) async throws -> ToolResult {
        guard a.bool("screenshot_after") == true else { return .text(message) }
        _ = await waitIdle(s, d, quietMs: 300, timeoutMs: 3000)
        var shotArgs: JSONObject = ["display": Int(d.id)]
        for k in ["session", "max_width", "max_height", "format"] { if let v = a[k] { shotArgs[k] = v } }
        var r = try await takeScreenshot(s, shotArgs)
        r.content.insert(["type": "text", "text": message], at: 0)
        return r
    }

    // MARK: Waiting

    /// Waits until the display has not changed for quietMs. Returns whether it did before the timeout.
    private func waitIdle(_ s: AgentSession, _ d: DisplayInfo, quietMs: Double, timeoutMs: Double) async -> (Bool, Double) {
        let start = uptimeNs()
        let deadline = start + UInt64(timeoutMs * 1e6)
        if d.streamed || s.version < 2 {
            while true {
                let now = uptimeNs()
                let quiet = Double(now - min(s.lastChangeNs, now)) / 1e6
                if quiet >= quietMs { return (true, Double(now - start) / 1e6) }
                if now >= deadline { return (false, Double(now - start) / 1e6) }
                await sleepMs(min(quietMs - quiet + 5, 50))
            }
        }
        // Another display: compare small screenshots.
        var last = try? await small(s, d)
        var stillSince = uptimeNs()
        while true {
            await sleepMs(100)
            let now = uptimeNs()
            let next = try? await small(s, d)
            if let a = last, let b = next, Images.difference(a, b) > 0.0005 { stillSince = now }
            last = next ?? last
            if Double(now - stillSince) / 1e6 >= quietMs { return (true, Double(now - start) / 1e6) }
            if now >= deadline { return (false, Double(now - start) / 1e6) }
        }
    }

    private func small(_ s: AgentSession, _ d: DisplayInfo) async throws -> CGImage? {
        let shot = try await s.screenshot(display: d.id, rect: nil, outWidth: 320, outHeight: max(1, Int(320 * d.frame.height / max(d.frame.width, 1))),
                                          cursor: false, format: "png")
        return Images.decode(shot.data)
    }

    // MARK: Text on the screen

    private struct Found {
        var line: TextLine
        var box: CGRect // display points
        var display: DisplayInfo
    }

    private func readText(_ s: AgentSession, _ a: JSONObject) async throws -> (DisplayInfo, CGRect, [Found]) {
        let d = try await display(s, a)
        let rect = try region(s, a, d) ?? CGRect(x: 0, y: 0, width: d.frame.width, height: d.frame.height)
        let shot = try await s.screenshot(display: d.id, rect: rect, outWidth: nil, outHeight: nil, cursor: false, format: "png")
        guard let image = Images.decode(shot.data) else { throw ToolError("The screenshot could not be read.") }
        let lines = try OCR.read(image, fast: a.bool("fast") == true)
        let sx = shot.rect.width / Double(image.width), sy = shot.rect.height / Double(image.height)
        func toPoints(_ b: CGRect) -> CGRect {
            CGRect(x: shot.rect.minX + b.minX * sx, y: shot.rect.minY + b.minY * sy, width: b.width * sx, height: b.height * sy)
        }
        return (d, shot.rect, lines.map { Found(line: $0, box: toPoints($0.box), display: d) })
    }

    private func matches(_ text: String, in lines: [Found], exact: Bool) -> [Found] {
        var out: [Found] = []
        for f in lines {
            let t = f.line.text
            if exact {
                if t.trimmingCharacters(in: .whitespaces).compare(text, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame {
                    out.append(f)
                }
                continue
            }
            var searchStart = t.startIndex
            while searchStart < t.endIndex,
                  let r = t.range(of: text, options: [.caseInsensitive, .diacriticInsensitive], range: searchStart..<t.endIndex) {
                var m = f
                let sub = f.line.subBox(of: r)
                let sx = f.box.width / max(f.line.box.width, 1), sy = f.box.height / max(f.line.box.height, 1)
                m.box = CGRect(x: f.box.minX + (sub.minX - f.line.box.minX) * sx, y: f.box.minY + (sub.minY - f.line.box.minY) * sy,
                               width: sub.width * sx, height: sub.height * sy)
                out.append(m)
                searchStart = r.upperBound
            }
        }
        return out
    }

    private func where_(_ s: AgentSession, _ f: Found) -> String {
        let c = CGPoint(x: f.box.midX, y: f.box.midY)
        var text = "\"\(f.line.text)\" at points \(fmt(c.x.rounded())),\(fmt(c.y.rounded())) (box \(fmt(f.box.minX.rounded())),\(fmt(f.box.minY.rounded())) \(fmt(f.box.width.rounded()))x\(fmt(f.box.height.rounded())))"
        if let m = s.mapping(f.display.id), m.rect.contains(c) {
            let ix = (c.x - m.rect.minX) * Double(m.imageWidth) / m.rect.width
            let iy = (c.y - m.rect.minY) * Double(m.imageHeight) / m.rect.height
            text += ", screenshot pixel \(Int(ix.rounded())),\(Int(iy.rounded()))"
        }
        return text
    }

    // MARK: Input helpers

    private func modifiers(_ a: JSONObject) throws -> [UInt16] {
        var names: [String] = []
        if let s = a["modifiers"] as? String { names = s.split(whereSeparator: { $0 == "+" || $0 == "," || $0 == " " }).map(String.init) }
        if let l = a["modifiers"] as? [Any] { names = l.compactMap { $0 as? String } }
        return try names.map {
            guard let c = Keys.code($0), Keys.modifierCodes.contains(c) else {
                throw ToolError("\($0) is not a modifier (cmd, shift, option, ctrl, fn).")
            }
            return c
        }
    }

    private func buttonNumber(_ a: JSONObject) throws -> Int {
        switch (a.string("button") ?? "left").lowercased() {
        case "left", "0": return 0
        case "right", "1": return 1
        case "middle", "center", "2": return 2
        case "back", "3": return 3
        case "forward", "4": return 4
        default: throw ToolError("button is left, right, middle, back or forward.")
        }
    }

    /// The pointer's place now, in the streamed display's points.
    private func pointerNow(_ s: AgentSession, _ d: DisplayInfo) throws -> CGPoint {
        guard let c = s.cursorPixels, let w = s.welcome, w.width > 0, w.height > 0, d.streamed || s.version < 2 else {
            throw ToolError("Give x and y (the pointer's place on that display is not known).")
        }
        return CGPoint(x: c.x * w.displayWidth / Double(w.width), y: c.y * w.displayHeight / Double(w.height))
    }

    private func press(_ s: AgentSession, _ codes: [UInt16], holdMs: Double = 15) async throws {
        for c in codes { try s.key(c, down: true); await sleepMs(4) }
        await sleepMs(holdMs)
        for c in codes.reversed() { try s.key(c, down: false); await sleepMs(4) }
    }

    private func globalText(_ d: DisplayInfo, _ p: CGPoint) -> String {
        "\(fmt((d.frame.minX + p.x).rounded())),\(fmt((d.frame.minY + p.y).rounded()))"
    }

    // MARK: The tools

    private func makeTools() -> [Tool] {
        let session = p("string", "The session (from connect). Optional when only one is open.")
        let displayP = p("integer", "The display's id (from connect or get_screen_state). Default: the streamed display.")
        let space = p("string", "What x and y mean: screenshot (the default): pixels of the latest screenshot of this display; points: the display's own points (top left 0,0); global: macOS global points.", values: ["screenshot", "points", "global"])
        let shotAfter = p("boolean", "Wait for the screen to settle (up to 3 s) and return a screenshot.")
        var t: [Tool] = []

        t.append(Tool(name: "list_hosts", description: "Find Macs running macrdp on the local network (Bonjour), and the hosts in macrdp-mcp's settings. Connect to one by its name.",
                      properties: ["seconds": p("number", "How long to look (default 2).")], readOnly: true) { a in
            let hosts = await Discovery.browse(seconds: min(max(a.double("seconds") ?? 2, 0.5), 15))
            self.lock.locked { for h in hosts { self.found[h.name.lowercased()] = h } }
            var lines = hosts.map { "- \($0.name)" + ($0.interface.map { " (via \($0))" } ?? "") }
            if let saved = Config.load()["hosts"] as? JSONObject {
                for (alias, v) in saved.sorted(by: { $0.key < $1.key }) {
                    let o = v as? JSONObject ?? [:]
                    lines.append("- \(alias) (saved: \(o.string("host") ?? alias):\(o.int("port") ?? 3399))")
                }
            }
            return .text(lines.isEmpty ? "No Mac running macrdp answered. Connect by address instead (connect with host)." : "Macs running macrdp:\n" + lines.joined(separator: "\n"))
        })

        t.append(Tool(name: "connect", description: "Connect to a Mac running macrdp and sign in. The password comes from the password argument, else the Keychain (macrdp-mcp set-password HOST USER), else MACRDP_PASSWORD. Returns the session's name and the Mac's displays. Several sessions can be open at once.",
                      properties: [
                          "host": p("string", "A name from list_hosts, a saved host, an address or a host name (host:port works)."),
                          "port": p("integer", "Port of macrdp's viewer protocol (default 3399)."),
                          "user": p("string", "The Mac's user name (default: from settings, MACRDP_USER, or this Mac's user)."),
                          "password": p("string", "The user's password (else Keychain or MACRDP_PASSWORD)."),
                          "name": p("string", "A name for the session (default s1, s2...)."),
                          "trust_new_certificate": p("boolean", "Accept the Mac's certificate even if it changed since the last connection."),
                          "codec": p("string", "Video format of the stream", values: ["auto", "hevc444", "hevc", "h264"]),
                          "fps": p("integer", "Frames per second of the stream (default 30)."),
                      ], required: ["host"]) { a in
            try await self.connect(a)
        })

        t.append(Tool(name: "disconnect", description: "Close a session.", properties: ["session": session]) { a in
            let s = try self.session(a)
            s.stop()
            self.lock.locked { self.sessions[s.name] = nil }
            return .text("Disconnected \(s.name) (\(s.label)).")
        })

        t.append(Tool(name: "list_sessions", description: "The open sessions.", properties: [:], readOnly: true) { _ in
            let all = self.lock.locked { self.sessions.values.sorted { $0.name < $1.name } }
            if all.isEmpty { return .text("No sessions.") }
            return .text(all.map { s in
                "- \(s.name): \(s.user)@\(s.label), " + (s.closedReason.map { "closed: \($0)" } ?? "connected for \(Int(Date().timeIntervalSince(s.connectedAt))) s")
            }.joined(separator: "\n"))
        })

        t.append(Tool(name: "get_screen_state", description: "What the remote Mac is doing: the app in front, the windows on screen with their frames (global points), the pointer, the displays, whether the screen is locked, and how long since the picture last changed.",
                      properties: ["session": session, "windows": p("boolean", "List the windows (default true).")], readOnly: true) { a in
            let s = try self.session(a)
            var out: JSONObject = [:]
            if s.version >= 2 {
                out = try await s.request("state").0
                if a.bool("windows") == false { out["windows"] = nil }
                _ = try? await s.refreshDisplays()
            }
            out["displays"] = s.displays.map(\.json)
            out["session"] = s.name
            out["msSinceScreenChanged"] = Int(Double(uptimeNs() - min(s.lastChangeNs, uptimeNs())) / 1e6)
            if let st = s.stats { out["stream"] = st.description }
            return .text(jsonText(out))
        })

        t.append(Tool(name: "screenshot", description: "A lossless screenshot of a display (or part of it), scaled to fit 1280x800 unless asked otherwise. Its pixel coordinates are what the pointer tools take by default.",
                      properties: [
                          "session": session, "display": displayP, "region": regionProp, "space": space,
                          "max_width": p("integer", "Largest width in pixels (default 1280)."),
                          "max_height": p("integer", "Largest height in pixels (default 800)."),
                          "full_resolution": p("boolean", "The display's own pixels, not scaled down."),
                          "format": p("string", "png (default) or jpeg", values: ["png", "jpeg"]),
                          "quality": p("number", "JPEG quality, 0.1 to 1."),
                          "cursor": p("boolean", "Draw the pointer (default true)."),
                          "save_to": p("string", "Save it to this file on this computer instead of returning it."),
                          "return_image": p("boolean", "With save_to, also return the image."),
                      ], readOnly: true) { a in
            try await self.takeScreenshot(try self.session(a), a)
        })

        t.append(Tool(name: "move_mouse", description: "Move the pointer.",
                      properties: ["session": session, "x": p("number", "x"), "y": p("number", "y"), "display": displayP, "space": space, "screenshot_after": shotAfter],
                      required: ["x", "y"]) { a in
            let s = try self.session(a)
            let (d, pt) = try self.point(s, a, try await self.display(s, a))
            try await s.pointer("move", display: d.id, at: pt)
            return try await self.after(s, a, d, "Moved the pointer to \(self.globalText(d, pt)) (global points).")
        })

        t.append(Tool(name: "click", description: "Click (or double or triple click) at x, y, or where the pointer is. Modifiers are held during the click (cmd-click, shift-click).",
                      properties: [
                          "session": session, "x": p("number", "x"), "y": p("number", "y"), "display": displayP, "space": space,
                          "button": p("string", "left (default), right, middle, back, forward", values: ["left", "right", "middle", "back", "forward"]),
                          "count": p("integer", "1 (default), 2 for a double click, 3 for a triple click."),
                          "modifiers": p("array", "Keys held during the click: cmd, shift, option, ctrl, fn."),
                          "screenshot_after": shotAfter,
                      ]) { a in
            let s = try self.session(a)
            var d = try await self.display(s, a)
            var pt: CGPoint
            if a["x"] != nil || a["y"] != nil {
                (d, pt) = try self.point(s, a, d)
            } else {
                pt = try self.pointerNow(s, d)
            }
            let button = try self.buttonNumber(a)
            let count = min(max(a.int("count") ?? 1, 1), 3)
            let mods = try self.modifiers(a)
            for m in mods { try s.key(m, down: true) }
            try await s.pointer("move", display: d.id, at: pt)
            await sleepMs(30)
            for i in 0..<count {
                try await s.pointer("down", display: d.id, at: pt, button: button)
                await sleepMs(20)
                try await s.pointer("up", display: d.id, at: pt, button: button)
                if i < count - 1 { await sleepMs(40) }
            }
            for m in mods.reversed() { try s.key(m, down: false) }
            let what = count == 1 ? "Clicked" : count == 2 ? "Double-clicked" : "Triple-clicked"
            return try await self.after(s, a, d, "\(what) at \(self.globalText(d, pt)) (global points).")
        })

        t.append(Tool(name: "mouse_button", description: "Press or release a mouse button (for drags and long presses the other tools don't cover).",
                      properties: ["session": session, "action": p("string", "down or up", values: ["down", "up"]),
                                   "button": p("string", "left (default), right, middle", values: ["left", "right", "middle", "back", "forward"]),
                                   "x": p("number", "x (default: where the pointer is)"), "y": p("number", "y"), "display": displayP, "space": space],
                      required: ["action"]) { a in
            let s = try self.session(a)
            var d = try await self.display(s, a)
            var pt: CGPoint
            if a["x"] != nil { (d, pt) = try self.point(s, a, d) } else { pt = try self.pointerNow(s, d) }
            let action = a.string("action") == "up" ? "up" : "down"
            try await s.pointer(action, display: d.id, at: pt, button: try self.buttonNumber(a))
            return .text("Mouse button \(action) at \(self.globalText(d, pt)) (global points).")
        })

        t.append(Tool(name: "drag", description: "Drag from one point to another with a button held (move a window, select text, drop a file).",
                      properties: [
                          "session": session, "from_x": p("number", "Start x"), "from_y": p("number", "Start y"),
                          "to_x": p("number", "End x"), "to_y": p("number", "End y"), "display": displayP, "space": space,
                          "button": p("string", "left (default), right, middle", values: ["left", "right", "middle"]),
                          "duration_ms": p("integer", "How long the move takes (default 400)."),
                          "modifiers": p("array", "Keys held during the drag."),
                          "screenshot_after": shotAfter,
                      ], required: ["from_x", "from_y", "to_x", "to_y"]) { a in
            let s = try self.session(a)
            let d0 = try await self.display(s, a)
            let (d, from) = try self.point(s, a, d0, x: "from_x", y: "from_y")
            let (_, to) = try self.point(s, a, d, x: "to_x", y: "to_y", space: a.string("space") == "global" ? "global" : nil)
            let button = try self.buttonNumber(a)
            let duration = min(max(a.double("duration_ms") ?? 400, 50), 10000)
            let steps = max(8, Int(duration / 16))
            let mods = try self.modifiers(a)
            for m in mods { try s.key(m, down: true) }
            try await s.pointer("move", display: d.id, at: from)
            await sleepMs(40)
            try await s.pointer("down", display: d.id, at: from, button: button)
            await sleepMs(60)
            for i in 1...steps {
                let f = Double(i) / Double(steps)
                try await s.pointer("move", display: d.id, at: CGPoint(x: from.x + (to.x - from.x) * f, y: from.y + (to.y - from.y) * f))
                await sleepMs(duration / Double(steps))
            }
            await sleepMs(60)
            try await s.pointer("up", display: d.id, at: to, button: button)
            for m in mods.reversed() { try s.key(m, down: false) }
            return try await self.after(s, a, d, "Dragged from \(self.globalText(d, from)) to \(self.globalText(d, to)) (global points).")
        })

        t.append(Tool(name: "scroll", description: "Scroll, like a trackpad, where the pointer is or at x, y.",
                      properties: [
                          "session": session, "direction": p("string", "up, down, left or right (what you want to see more of: down shows what is below)", values: ["up", "down", "left", "right"]),
                          "amount": p("number", "How far, in points (default 300; a screenful is about the window's height)."),
                          "x": p("number", "x (default: where the pointer is)"), "y": p("number", "y"), "display": displayP, "space": space,
                          "screenshot_after": shotAfter,
                      ], required: ["direction"]) { a in
            let s = try self.session(a)
            var d = try await self.display(s, a)
            if a["x"] != nil {
                var pt = CGPoint.zero
                (d, pt) = try self.point(s, a, d)
                try await s.pointer("move", display: d.id, at: pt)
                await sleepMs(30)
            }
            let amount = min(max(a.double("amount") ?? 300, 1), 100_000)
            var dx = 0.0, dy = 0.0
            switch a.string("direction") ?? "down" {
            case "up": dy = 1
            case "down": dy = -1
            case "left": dx = 1
            case "right": dx = -1
            default: throw ToolError("direction is up, down, left or right.")
            }
            // As a trackpad scrolls: began, changed..., ended.
            var left = amount
            var phase = 1
            while left > 0 {
                let step = min(left, 30)
                try s.scroll(dx: dx * step, dy: dy * step, phase: phase)
                phase = 2
                left -= step
                await sleepMs(8)
            }
            try s.scroll(dx: 0, dy: 0, phase: 3)
            return try await self.after(s, a, d, "Scrolled \(a.string("direction") ?? "down") by \(fmt(amount)) points.")
        })

        t.append(Tool(name: "type_text", description: "Type text into whatever has the keyboard focus. New lines press Return and tabs press Tab. method keys types each character as a key press on a US layout (for apps that ignore typed text, like some terminals or virtual machines).",
                      properties: [
                          "session": session, "text": p("string", "The text."),
                          "method": p("string", "unicode (default) or keys", values: ["unicode", "keys"]),
                          "delay_ms": p("number", "Pause between key presses with method keys (default 8)."),
                          "screenshot_after": shotAfter,
                      ], required: ["text"]) { a in
            let s = try self.session(a)
            guard let text = a["text"] as? String, !text.isEmpty else { throw ToolError("Give text.") }
            if a.string("method") == "keys" {
                let delay = a.double("delay_ms") ?? 8
                for ch in text {
                    if let (shift, code) = Keys.keystroke(ch) {
                        try await self.press(s, shift ? [Keys.codes["shift"]!, code] : [code], holdMs: 5)
                    } else {
                        try s.text(String(ch))
                    }
                    await sleepMs(delay)
                }
            } else {
                var chunk = ""
                func flush() async throws {
                    guard !chunk.isEmpty else { return }
                    // The Mac's side types 20 characters at a time; keep messages short.
                    var rest = Substring(chunk)
                    while !rest.isEmpty {
                        let part = rest.prefix(400)
                        try s.text(String(part))
                        rest = rest.dropFirst(part.count)
                        await sleepMs(Double(part.count) * 0.3 + 5)
                    }
                    chunk = ""
                }
                for ch in text {
                    if ch == "\n" || ch == "\r\n" || ch == "\r" || ch == "\t" {
                        try await flush()
                        try await self.press(s, [ch == "\t" ? Keys.codes["tab"]! : Keys.codes["return"]!])
                        await sleepMs(10)
                    } else {
                        chunk.append(ch)
                    }
                }
                try await flush()
            }
            let d = try await self.display(s, a)
            return try await self.after(s, a, d, "Typed \(text.count) characters.")
        })

        t.append(Tool(name: "press_keys", description: "Press key combinations, one after another: \"cmd+c\", \"cmd+shift+4\", \"return\", \"escape\", \"cmd+tab\". Several can go in one string separated by spaces (\"cmd+a delete\") or as a list. Names: cmd, shift, option (alt), ctrl, fn, return, tab, space, delete (backspace), forwarddelete, escape, up, down, left, right, home, end, pageup, pagedown, f1 to f20, or a character.",
                      properties: [
                          "session": session, "keys": p("string", "The combinations (a string, or a list of strings)."),
                          "repeat": p("integer", "Press them this many times (default 1)."),
                          "hold_ms": p("number", "How long each combination is held (default 15)."),
                          "screenshot_after": shotAfter,
                      ], required: ["keys"]) { a in
            let s = try self.session(a)
            let combos = try Keys.combos(a["keys"])
            let times = min(max(a.int("repeat") ?? 1, 1), 200)
            for _ in 0..<times {
                for c in combos {
                    try await self.press(s, c, holdMs: a.double("hold_ms") ?? 15)
                    await sleepMs(25)
                }
            }
            let d = try await self.display(s, a)
            return try await self.after(s, a, d, "Pressed \((a["keys"] as? String) ?? "the keys")" + (times > 1 ? " \(times) times." : "."))
        })

        t.append(Tool(name: "hold_keys", description: "Hold keys down, or let them go (a modifier held across several clicks, a game key). Always let go of what you hold.",
                      properties: ["session": session, "keys": p("string", "The keys, like \"shift\" or \"cmd+option\"."),
                                   "action": p("string", "down or up", values: ["down", "up"])],
                      required: ["keys", "action"]) { a in
            let s = try self.session(a)
            let codes = try Keys.combos(a["keys"]).flatMap { $0 }
            if a.string("action") == "up" {
                for c in codes.reversed() { try s.key(c, down: false) }
                return .text("Let go of \(a.string("keys") ?? "the keys").")
            }
            for c in codes { try s.key(c, down: true) }
            return .text("Holding \(a.string("keys") ?? "the keys") down.")
        })

        t.append(Tool(name: "clipboard_get", description: "The remote Mac's clipboard: its text, and with image true its picture.",
                      properties: ["session": session, "image": p("boolean", "Also return the picture on the clipboard, if any.")], readOnly: true) { a in
            let s = try self.session(a)
            let (json, payload) = try await s.request("clipboard.get", ["image": a.bool("image") ?? false])
            var r = ToolResult()
            if let text = json["text"] as? String {
                r.addText(text)
            } else {
                r.addText("The clipboard holds no text (types: \((json["types"] as? [String] ?? []).joined(separator: ", ")))." + ((json.bool("hasImage") ?? false) && a.bool("image") != true ? " It holds a picture: ask with image true." : ""))
            }
            if !payload.isEmpty { r.addImage(payload, mime: "image/png") }
            return r
        })

        t.append(Tool(name: "clipboard_set", description: "Put text, or a picture from a file on this computer, on the remote Mac's clipboard (then paste with press_keys cmd+v).",
                      properties: ["session": session, "text": p("string", "The text."),
                                   "image_path": p("string", "A picture file on this computer (PNG, JPEG, TIFF...).")]) { a in
            let s = try self.session(a)
            if let path = a.string("image_path") {
                let data = try Data(contentsOf: URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
                guard data.count < 15 << 20 else { throw ToolError("The picture is larger than 15 MB.") }
                var args: JSONObject = ["image": true]
                if let text = a["text"] as? String { args["text"] = text }
                _ = try await s.request("clipboard.set", args, payload: data)
                return .text("The picture is on the clipboard.")
            }
            guard let text = a["text"] as? String else { throw ToolError("Give text or image_path.") }
            _ = try await s.request("clipboard.set", ["text": text])
            return .text("The text is on the clipboard (\(text.count) characters).")
        })

        t.append(Tool(name: "upload_file", description: "Copy a file to the remote Mac: from a file on this computer (local_path) or from text (content). Folders on the way are created. ~ is the remote user's home.",
                      properties: ["session": session, "remote_path": p("string", "Where on the remote Mac."),
                                   "local_path": p("string", "The file on this computer."),
                                   "content": p("string", "Or the file's text."),
                                   "mode": p("string", "Permissions, in octal (like 755 for a script).")],
                      required: ["remote_path"]) { a in
            let s = try self.session(a)
            guard let remote = a.string("remote_path") else { throw ToolError("Give remote_path.") }
            let data: Data
            if let local = a.string("local_path") {
                data = try Data(contentsOf: URL(fileURLWithPath: (local as NSString).expandingTildeInPath))
            } else if let content = a["content"] as? String {
                data = Data(content.utf8)
            } else {
                throw ToolError("Give local_path or content.")
            }
            let chunk = 4 << 20
            var offset = 0
            var size = 0
            repeat {
                let end = min(offset + chunk, data.count)
                var args: JSONObject = ["path": remote, "offset": offset, "truncate": offset == 0, "mkdirs": offset == 0]
                if let mode = a.string("mode"), let m = Int(mode, radix: 8) { args["mode"] = m }
                let (json, _) = try await s.request("file.write", args, payload: data.subdata(in: offset..<end), timeout: 60)
                size = json.int("size") ?? end
                offset = end
            } while offset < data.count
            return .text("Wrote \(remote) on the remote Mac (\(size) bytes).")
        })

        t.append(Tool(name: "download_file", description: "Copy a file from the remote Mac to this computer (local_path), or return it as text when it is small text and no local_path is given.",
                      properties: ["session": session, "remote_path": p("string", "The file on the remote Mac (~ is the remote user's home)."),
                                   "local_path": p("string", "Where to save it on this computer.")],
                      required: ["remote_path"], readOnly: true) { a in
            let s = try self.session(a)
            guard let remote = a.string("remote_path") else { throw ToolError("Give remote_path.") }
            var data = Data()
            var eof = false
            var total = 0
            while !eof {
                let (json, chunk) = try await s.request("file.read", ["path": remote, "offset": data.count, "length": 4 << 20], timeout: 60)
                data.append(chunk)
                total = json.int("size") ?? data.count
                eof = (json.bool("eof") ?? true) || chunk.isEmpty
                if a.string("local_path") == nil && data.count > 1 << 20 {
                    throw ToolError("The file is \(total) bytes: give local_path to save it.")
                }
            }
            if let local = a.string("local_path") {
                let url = URL(fileURLWithPath: (local as NSString).expandingTildeInPath)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url)
                return .text("Saved \(remote) to \(url.path) (\(data.count) bytes).")
            }
            guard let text = String(data: data, encoding: .utf8) else {
                throw ToolError("The file is not text (\(data.count) bytes): give local_path to save it.")
            }
            return .text(text)
        })

        t.append(Tool(name: "list_remote_files", description: "List a folder on the remote Mac (or describe a file). ~ is the remote user's home.",
                      properties: ["session": session, "path": p("string", "The folder (default the home folder).")], readOnly: true) { a in
            let s = try self.session(a)
            var args: JSONObject = [:]
            if let path = a.string("path") { args["path"] = path }
            let (json, _) = try await s.request("file.list", args)
            guard let entries = json["entries"] as? [JSONObject] else { return .text(jsonText(json)) }
            var lines = ["\(json.string("path") ?? "") (\(json.int("total") ?? entries.count) entries)"]
            for e in entries {
                let type = e.string("type") ?? ""
                lines.append((type == "directory" ? "\(e.string("name") ?? "")/" : e.string("name") ?? "")
                             + (type == "file" ? "  \(e.int("size") ?? 0) bytes" : type == "link" ? "  (link)" : ""))
            }
            return .text(lines.joined(separator: "\n"))
        })

        t.append(Tool(name: "wait_for_change", description: "Wait until the screen changes after your last action (or from now), for things that take a moment (a window opening, a page loading).",
                      properties: ["session": session, "display": displayP, "timeout_ms": p("integer", "Give up after this long (default 5000)."),
                                   "from_now": p("boolean", "Only count changes from now, not since the last action.")], readOnly: true) { a in
            let s = try self.session(a)
            let d = try await self.display(s, a)
            let timeout = min(max(a.double("timeout_ms") ?? 5000, 0), 120_000)
            let start = uptimeNs()
            let base = a.bool("from_now") == true ? start : max(s.lastActionNs, 1)
            if d.streamed || s.version < 2 {
                while uptimeNs() - start < UInt64(timeout * 1e6) {
                    if s.lastChangeNs > base {
                        return .text("The screen changed \(Int(Double(s.lastChangeNs - min(base, s.lastChangeNs)) / 1e6)) ms after \(a.bool("from_now") == true ? "the call" : "the last action").")
                    }
                    await sleepMs(20)
                }
                return .text("No change within \(Int(timeout)) ms.")
            }
            let first = try await self.small(s, d)
            while uptimeNs() - start < UInt64(timeout * 1e6) {
                await sleepMs(100)
                if let a = first, let b = try await self.small(s, d), Images.difference(a, b) > 0.0005 {
                    return .text("The display changed after \(Int(Double(uptimeNs() - start) / 1e6)) ms.")
                }
            }
            return .text("No change within \(Int(timeout)) ms.")
        })

        t.append(Tool(name: "wait_for_idle", description: "Wait until the screen has stopped changing (animations finished, the page drawn).",
                      properties: ["session": session, "display": displayP,
                                   "quiet_ms": p("integer", "How long it must stay still (default 500)."),
                                   "timeout_ms": p("integer", "Give up after this long (default 10000)."),
                                   "screenshot_after": shotAfter], readOnly: true) { a in
            let s = try self.session(a)
            let d = try await self.display(s, a)
            let (ok, ms) = await self.waitIdle(s, d, quietMs: min(max(a.double("quiet_ms") ?? 500, 50), 60_000),
                                               timeoutMs: min(max(a.double("timeout_ms") ?? 10_000, 0), 300_000))
            var b = a
            if b.bool("screenshot_after") == true { b["display"] = Int(d.id) }
            var r = ToolResult()
            let message = ok ? "The screen is still (after \(Int(ms)) ms)." : "The screen was still changing after \(Int(ms)) ms."
            if a.bool("screenshot_after") == true {
                r = try await self.takeScreenshot(s, b)
                r.content.insert(["type": "text", "text": message], at: 0)
                return r
            }
            return .text(message)
        })

        t.append(Tool(name: "read_screen_text", description: "Read the text on a display (or part of it) with text recognition, line by line with each line's place in the display's points.",
                      properties: ["session": session, "display": displayP, "region": regionProp, "space": space,
                                   "fast": p("boolean", "Quicker, less accurate recognition.")], readOnly: true) { a in
            let s = try self.session(a)
            let (d, _, lines) = try await self.readText(s, a)
            if lines.isEmpty { return .text("No text found on display \(d.id).") }
            return .text("Text on display \(d.id) (centre points; click them with space points):\n" + lines.map {
                "\(fmt($0.box.midX.rounded())),\(fmt($0.box.midY.rounded()))  \($0.line.text)"
            }.joined(separator: "\n"))
        })

        t.append(Tool(name: "find_text", description: "Find text on a display with text recognition. Returns each place it appears, in the display's points (click with space points) and in the latest screenshot's pixels.",
                      properties: ["session": session, "text": p("string", "What to look for (case doesn't matter)."), "display": displayP,
                                   "region": regionProp, "space": space, "exact": p("boolean", "The whole line must be this text.")],
                      required: ["text"], readOnly: true) { a in
            let s = try self.session(a)
            guard let text = a.string("text") else { throw ToolError("Give text.") }
            let (d, _, lines) = try await self.readText(s, a)
            let found = self.matches(text, in: lines, exact: a.bool("exact") == true)
            if found.isEmpty { return .text("\"\(text)\" is not on display \(d.id).") }
            return .text("Found \(found.count) on display \(d.id):\n" + found.enumerated().map { "\($0.offset + 1). " + self.where_(s, $0.element) }.joined(separator: "\n"))
        })

        t.append(Tool(name: "click_text", description: "Find text on a display and click its middle (a button, a menu item, a link).",
                      properties: ["session": session, "text": p("string", "The text to click."), "display": displayP,
                                   "occurrence": p("integer", "Which one, when it appears more than once (1 is the topmost; default 1)."),
                                   "exact": p("boolean", "The whole line must be this text."),
                                   "button": p("string", "left (default), right, middle", values: ["left", "right", "middle"]),
                                   "count": p("integer", "2 for a double click."),
                                   "region": regionProp, "space": space, "screenshot_after": shotAfter],
                      required: ["text"]) { a in
            let s = try self.session(a)
            guard let text = a.string("text") else { throw ToolError("Give text.") }
            let (d, _, lines) = try await self.readText(s, a)
            let found = self.matches(text, in: lines, exact: a.bool("exact") == true)
            let n = a.int("occurrence") ?? 1
            guard n >= 1, n <= found.count else {
                throw ToolError(found.isEmpty ? "\"\(text)\" is not on display \(d.id)." : "\"\(text)\" appears \(found.count) times, not \(n).")
            }
            let f = found[n - 1]
            let pt = CGPoint(x: f.box.midX, y: f.box.midY)
            let button = try self.buttonNumber(a)
            try await s.pointer("move", display: d.id, at: pt)
            await sleepMs(30)
            for i in 0..<min(max(a.int("count") ?? 1, 1), 3) {
                if i > 0 { await sleepMs(40) }
                try await s.pointer("down", display: d.id, at: pt, button: button)
                await sleepMs(20)
                try await s.pointer("up", display: d.id, at: pt, button: button)
            }
            return try await self.after(s, a, d, "Clicked " + self.where_(s, f) + (found.count > 1 ? " (\(found.count) matches)." : "."))
        })

        t.append(Tool(name: "wait_for_text", description: "Wait until text appears on a display (or, with gone, until it goes away).",
                      properties: ["session": session, "text": p("string", "The text."), "display": displayP, "region": regionProp, "space": space,
                                   "gone": p("boolean", "Wait for it to disappear instead."),
                                   "timeout_ms": p("integer", "Give up after this long (default 15000)."),
                                   "exact": p("boolean", "The whole line must be this text.")],
                      required: ["text"], readOnly: true) { a in
            let s = try self.session(a)
            guard let text = a.string("text") else { throw ToolError("Give text.") }
            let gone = a.bool("gone") == true
            let timeout = min(max(a.double("timeout_ms") ?? 15000, 0), 600_000)
            let start = uptimeNs()
            var lastChange: UInt64 = 0
            repeat {
                let change = s.lastChangeNs
                if change != lastChange || lastChange == 0 || s.version >= 2 {
                    lastChange = change
                    var b = a
                    b["fast"] = false
                    let (d, _, lines) = try await self.readText(s, b)
                    let found = self.matches(text, in: lines, exact: a.bool("exact") == true)
                    let ms = Int(Double(uptimeNs() - start) / 1e6)
                    if gone && found.isEmpty { return .text("\"\(text)\" is gone from display \(d.id) (after \(ms) ms).") }
                    if !gone, let f = found.first { return .text("Found after \(ms) ms: " + self.where_(s, f)) }
                }
                await sleepMs(250)
            } while uptimeNs() - start < UInt64(timeout * 1e6)
            return .text(gone ? "\"\(text)\" was still there after \(Int(timeout)) ms." : "\"\(text)\" did not appear within \(Int(timeout)) ms.")
        })

        t.append(Tool(name: "open", description: "Open an app, a file, a folder or a URL on the remote Mac (as the open command does) and bring it to the front.",
                      properties: ["session": session, "app": p("string", "An app's name (Safari, TextEdit, Terminal)."),
                                   "bundle_id": p("string", "Or an app's bundle id (com.apple.Safari)."),
                                   "url": p("string", "A URL to open (in the app, if one is given)."),
                                   "path": p("string", "A file or folder on the remote Mac to open."),
                                   "background": p("boolean", "Leave it behind the app in front."),
                                   "screenshot_after": shotAfter]) { a in
            let s = try self.session(a)
            var args: JSONObject = [:]
            if let v = a.string("app") { args["app"] = v }
            if let v = a.string("bundle_id") { args["bundleId"] = v }
            if let v = a.string("url") { args["url"] = v }
            if let v = a.string("path") { args["path"] = v }
            if a.bool("background") == true { args["background"] = true }
            s.markAction()
            _ = try await s.request("open", args, timeout: 60)
            let d = try await self.display(s, a)
            if a.bool("screenshot_after") == true { await sleepMs(500) }
            return try await self.after(s, a, d, "Opened \(a.string("app") ?? a.string("bundle_id") ?? a.string("url") ?? a.string("path") ?? "it").")
        })

        t.append(Tool(name: "ui_tree", description: "The accessibility tree of an app's focused window (or its menu bar): each element's path, role, title, value and frame in global points. More reliable than pixels for finding controls; act on them with ui_action, or click their frames with space global.",
                      properties: ["session": session, "app": p("string", "The app's name or bundle id (default: the app in front)."),
                                   "pid": p("integer", "Or its process id."),
                                   "root": p("string", "w (default): the focused window; m: the menu bar; a: the whole app; or a path from an earlier tree."),
                                   "max_depth": p("integer", "How deep (default 25)."), "max_nodes": p("integer", "How many elements (default 600).")],
                      readOnly: true) { a in
            let s = try self.session(a)
            var args: JSONObject = ["maxDepth": a.int("max_depth") ?? 25, "maxNodes": a.int("max_nodes") ?? 600]
            if let v = a.string("app") { args["app"] = v }
            if let v = a.int("pid") { args["pid"] = v }
            if let v = a.string("root") { args["root"] = v }
            let (json, _) = try await s.request("ui.tree", args, timeout: 30)
            var lines = ["\(json.string("app") ?? "") (pid \(json.int("pid") ?? 0)), \(json.int("nodes") ?? 0) elements" + ((json.bool("truncated") ?? false) ? ", cut short: ask for a deeper root or more nodes" : "")]
            func walk(_ n: JSONObject, _ depth: Int) {
                var parts = [n.string("path") ?? "", n.string("role") ?? "?"]
                if let v = n.string("subrole") { parts.append("(\(v))") }
                let labels: [(String, String)] = [("title", ""), ("value", "value="), ("description", "desc="),
                                                  ("placeholder", "placeholder="), ("identifier", "id=")]
                for (k, label) in labels {
                    guard let v = n[k] else { continue }
                    let flat = String(String(describing: v).replacingOccurrences(of: "\n", with: " ").prefix(120))
                    parts.append(label + "\"" + flat + "\"")
                }
                if let f = n.object("frame") {
                    parts.append("[\(fmt((f.double("x") ?? 0).rounded())),\(fmt((f.double("y") ?? 0).rounded())) \(fmt((f.double("width") ?? 0).rounded()))x\(fmt((f.double("height") ?? 0).rounded()))]")
                }
                if n.bool("focused") == true { parts.append("focused") }
                if n.bool("selected") == true { parts.append("selected") }
                if n.bool("enabled") == false { parts.append("disabled") }
                if let acts = n["actions"] as? [String], !acts.isEmpty {
                    let names = acts.map { $0.replacingOccurrences(of: "AX", with: "") }
                    parts.append("{" + names.joined(separator: ",") + "}")
                }
                if let c = n.int("childCount") { parts.append("+\(c) children not shown") }
                lines.append(String(repeating: "  ", count: depth) + parts.joined(separator: " "))
                for c in n["children"] as? [JSONObject] ?? [] { walk(c, depth + 1) }
            }
            if let tree = json.object("tree") { walk(tree, 0) }
            return .text(lines.joined(separator: "\n"))
        })

        t.append(Tool(name: "ui_action", description: "Act on an element from ui_tree by its path: press it (the default), another action it lists (ShowMenu, Increment, Confirm...), focus it, or set its value (a text field's text).",
                      properties: ["session": session, "path": p("string", "The element's path from ui_tree (like w/0/3)."),
                                   "app": p("string", "The app, as for ui_tree (default: the app in front)."), "pid": p("integer", "Or its process id."),
                                   "action": p("string", "The action (default Press; AX may be left out)."),
                                   "value": p("string", "Set the element's value to this instead."),
                                   "focus": p("boolean", "Focus the element instead."),
                                   "screenshot_after": shotAfter],
                      required: ["path"]) { a in
            let s = try self.session(a)
            guard let path = a.string("path") else { throw ToolError("Give path.") }
            var args: JSONObject = ["path": path]
            if let v = a.string("app") { args["app"] = v }
            if let v = a.int("pid") { args["pid"] = v }
            if var v = a.string("action") {
                if !v.hasPrefix("AX") { v = "AX" + v }
                args["action"] = v
            }
            if let v = a["value"] as? String { args["value"] = v }
            if a.bool("focus") == true { args["focus"] = true }
            s.markAction()
            let (json, _) = try await s.request("ui.action", args)
            let d = try await self.display(s, a)
            return try await self.after(s, a, d, "Done: \(json.string("done") ?? "ok") on \(path).")
        })

        return t
    }

    // MARK: Connecting

    private func connect(_ a: JSONObject) async throws -> ToolResult {
        guard var host = a.string("host") else { throw ToolError("Give host.") }
        var port = a.int("port") ?? 3399
        var user = a.string("user")
        if let saved = Config.host(host) {
            if let h = saved.string("host") { host = h }
            if a.int("port") == nil, let p = saved.int("port") { port = p }
            if user == nil { user = saved.string("user") }
        }
        // host:port (not an IPv6 address).
        if host.filter({ $0 == ":" }).count == 1, let i = host.lastIndex(of: ":"), let p = Int(host[host.index(after: i)...]) {
            port = p
            host = String(host[..<i])
        }
        let user_ = user ?? Config.defaultUser
        var endpoint: NWEndpoint
        var label = "\(host):\(port)"
        var found = lock.locked { self.found[host.lowercased()] }
        let looksLikeName = !host.contains(".") && !host.contains(":") && host.lowercased() != "localhost"
        if found == nil && looksLikeName {
            let hosts = await Discovery.browse(seconds: 2)
            lock.locked { for h in hosts { self.found[h.name.lowercased()] = h } }
            let want = host.lowercased()
            found = hosts.first(where: { $0.name.lowercased() == want }) ?? hosts.first(where: { $0.name.lowercased().hasPrefix(want) })
        }
        if let f = found {
            endpoint = f.endpoint
            label = f.name
        } else {
            guard let p = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { throw ToolError("Bad port.") }
            endpoint = .hostPort(host: NWEndpoint.Host(host), port: p)
        }
        let password = a.string("password") ?? Keychain.password(host: found?.name ?? host, user: user_)
            ?? Keychain.password(host: host, user: user_) ?? ProcessInfo.processInfo.environment["MACRDP_PASSWORD"]
        guard let password else {
            throw ToolError("No password for \(user_)@\(host). Give password, or store it once in this computer's Keychain with: macrdp-mcp set-password \(host) \(user_)")
        }
        let name: String = try lock.locked {
            if let n = a.string("name") {
                guard sessions[n] == nil else { throw ToolError("A session is already called \(n).") }
                return n
            }
            repeat { counter += 1 } while sessions["s\(counter)"] != nil
            return "s\(counter)"
        }
        var codec = ViewerCodec.auto
        switch a.string("codec") ?? "auto" {
        case "hevc444": codec = .hevc444
        case "hevc": codec = .hevc
        case "h264": codec = .h264
        default: break
        }
        let s = AgentSession(name: name, label: label, endpoint: endpoint, hostKey: "mcp:\(label)", user: user_,
                             password: password, trustNewCertificate: a.bool("trust_new_certificate") == true,
                             codec: codec, fps: min(max(a.int("fps") ?? 30, 1), 120))
        try await s.start()
        lock.locked { sessions[name] = s }
        var lines = ["Connected as session \(name) to \(s.welcome?.hostName ?? label) (\(label)) as \(user_)."]
        if s.version < 2 {
            lines.append("macrdp on that Mac is older than 0.0.11: screenshots come from the video stream and only the streamed display works; clipboard, files, screen state, opening apps and the accessibility tree need macrdp 0.0.11 or later there.")
        }
        lines.append("Displays:")
        for d in s.displays { lines.append("- " + describe(d)) }
        lines.append("Take a screenshot to see the screen; pointer tools then take that screenshot's pixel coordinates.")
        return .text(lines.joined(separator: "\n"))
    }
}
