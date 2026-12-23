// macrdp-mcp: an MCP server that is a macrdp client, so AI agents can see
// and work Macs that run macrdp on their own.
//
//   macrdp-mcp                         the MCP server, on stdin and stdout
//   macrdp-mcp set-password HOST [USER]  store a password in this Mac's Keychain
//   macrdp-mcp --version

import Darwin
import Foundation
import Security

let arguments = Array(CommandLine.arguments.dropFirst())

func readPassword(_ prompt: String) -> String? {
    if isatty(0) != 0 {
        var buf = [CChar](repeating: 0, count: 1024)
        guard let p = readpassphrase(prompt, &buf, buf.count, 0) else { return nil }
        let s = String(cString: p)
        buf.withUnsafeMutableBufferPointer { b in _ = memset(b.baseAddress, 0, b.count) }
        return s
    }
    return readLine(strippingNewline: true)
}

switch arguments.first {
case "--version", "-v", "version":
    print("macrdp-mcp \(mcpVersion)")
    exit(0)
case "--help", "-h", "help":
    print("""
    macrdp-mcp \(mcpVersion): an MCP server that connects AI agents to Macs running macrdp.

      macrdp-mcp                             run the MCP server (stdio)
      macrdp-mcp set-password HOST [USER]    store HOST's password in this Mac's Keychain
      macrdp-mcp --version

    Add it to Claude Code with:
      claude mcp add macrdp -- /usr/local/bin/macrdp-mcp

    Settings (optional): \(Config.file.path)
    """)
    exit(0)
case "set-password":
    guard arguments.count >= 2 else {
        FileHandle.standardError.write("usage: macrdp-mcp set-password HOST [USER]\n".data(using: .utf8)!)
        exit(2)
    }
    let host = arguments[1]
    let user = arguments.count >= 3 ? arguments[2] : Config.defaultUser
    guard let password = readPassword("Password for \(user) on \(host): "), !password.isEmpty else { exit(1) }
    let status = Keychain.save(host: host, user: user, password: password)
    if status != errSecSuccess {
        FileHandle.standardError.write("macrdp-mcp: the Keychain refused (\(status))\n".data(using: .utf8)!)
        exit(1)
    }
    print("Stored the password for \(user)@\(host) in the Keychain (service macrdp).")
    exit(0)
case nil:
    break
default:
    FileHandle.standardError.write("macrdp-mcp: unknown command \(arguments[0]); see --help\n".data(using: .utf8)!)
    exit(2)
}

setvbuf(stdout, nil, _IONBF, 0)
signal(SIGPIPE, SIG_IGN)
let server = MCPServer()
server.run()
// ViewerSession calls back on the main queue.
dispatchMain()
