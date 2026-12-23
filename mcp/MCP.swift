// macrdp-mcp: the Model Context Protocol over stdio (one JSON-RPC message
// a line), as Claude Code and other MCP clients run it.

import Foundation

/// macrdpMCPVersion comes from the Version.swift that tools/build-mcp.sh writes.
let mcpVersion = macrdpMCPVersion

final class MCPServer {
    private let tools = Tools()
    private let outLock = NSLock()
    private static let supported = ["2025-06-18", "2025-03-26", "2024-11-05"]

    static let instructions = """
    macrdp-mcp controls Macs that run macrdp, as a person at their keyboard would. \
    Start with connect (list_hosts finds Macs nearby), then screenshot to see the screen. \
    Pointer tools take the pixel coordinates of the latest screenshot of that display unless you pass space. \
    After an action, wait_for_idle (or screenshot_after on the action) before judging what happened. \
    find_text, click_text and wait_for_text read the screen's text; ui_tree and ui_action work with an app's controls directly. \
    open launches apps and URLs; clipboard_get/clipboard_set and upload_file/download_file move data. \
    Several sessions can be open at once: pass session when more than one is.
    """

    func run() {
        let thread = Thread {
            while let line = readLine(strippingNewline: true) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty { continue }
                self.handle(trimmed)
            }
            self.tools.closeAll()
            // Let the goodbyes go out.
            Thread.sleep(forTimeInterval: 0.2)
            exit(0)
        }
        thread.stackSize = 1 << 22
        thread.start()
    }

    private func send(_ message: JSONObject) {
        guard JSONSerialization.isValidJSONObject(message),
              var data = try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes]) else {
            log("could not encode a reply")
            return
        }
        data.append(0x0A)
        outLock.locked { FileHandle.standardOutput.write(data) }
    }

    private func reply(_ id: Any, _ result: JSONObject) {
        send(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func replyError(_ id: Any, _ code: Int, _ message: String) {
        send(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }

    private func handle(_ line: String) {
        guard let data = line.data(using: .utf8), let any = try? JSONSerialization.jsonObject(with: data) else {
            replyError(NSNull(), -32700, "Parse error")
            return
        }
        if let batch = any as? [Any] {
            for m in batch { if let o = m as? JSONObject { dispatch(o) } }
            return
        }
        guard let msg = any as? JSONObject else {
            replyError(NSNull(), -32600, "Invalid request")
            return
        }
        dispatch(msg)
    }

    private func dispatch(_ msg: JSONObject) {
        let method = msg["method"] as? String ?? ""
        let params = msg["params"] as? JSONObject ?? [:]
        guard let id = msg["id"], !(id is NSNull) else {
            // A notification (initialized, cancelled): nothing to answer.
            return
        }
        switch method {
        case "initialize":
            let asked = params.string("protocolVersion") ?? Self.supported[0]
            reply(id, [
                "protocolVersion": Self.supported.contains(asked) ? asked : Self.supported[0],
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "macrdp-mcp", "title": "macrdp", "version": mcpVersion],
                "instructions": Self.instructions,
            ])
        case "ping":
            reply(id, [:])
        case "tools/list":
            reply(id, ["tools": tools.list])
        case "tools/call":
            guard let name = params.string("name") else {
                replyError(id, -32602, "tools/call needs a name")
                return
            }
            let args = params["arguments"] as? JSONObject ?? [:]
            Task {
                let result = await self.tools.call(name, args)
                self.reply(id, result.json)
            }
        case "resources/list":
            reply(id, ["resources": []])
        case "prompts/list":
            reply(id, ["prompts": []])
        default:
            replyError(id, -32601, "Method not found: \(method)")
        }
    }
}
