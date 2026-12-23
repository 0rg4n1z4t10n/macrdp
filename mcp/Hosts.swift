// macrdp-mcp: finding Macs that run macrdp (Bonjour), the settings file and
// passwords in the Keychain.

import Foundation
import Network
import Security

struct FoundHost {
    var name: String
    var endpoint: NWEndpoint
    var interface: String?
}

enum Discovery {
    /// The Macs announcing macrdp (_macrdp._tcp) on the local network.
    static func browse(seconds: Double) async -> [FoundHost] {
        await withCheckedContinuation { (c: CheckedContinuation<[FoundHost], Never>) in
            let queue = DispatchQueue(label: "macrdp.mcp.browse")
            let browser = NWBrowser(for: .bonjour(type: "_macrdp._tcp", domain: nil), using: NWParameters())
            var found: [String: FoundHost] = [:]
            var done = false
            browser.browseResultsChangedHandler = { results, _ in
                for r in results {
                    if case let .service(name, _, _, interface) = r.endpoint {
                        found[name] = FoundHost(name: name, endpoint: r.endpoint, interface: interface?.name)
                    }
                }
            }
            browser.stateUpdateHandler = { state in
                if case .failed = state, !done {
                    done = true
                    browser.cancel()
                    c.resume(returning: Array(found.values))
                }
            }
            browser.start(queue: queue)
            queue.asyncAfter(deadline: .now() + seconds) {
                guard !done else { return }
                done = true
                browser.cancel()
                c.resume(returning: found.values.sorted { $0.name < $1.name })
            }
        }
    }
}

/// ~/Library/Application Support/macrdp-mcp/config.json, all optional:
///   { "user": "default user name",
///     "hosts": { "studio": { "host": "192.168.1.20", "port": 3399, "user": "pedro" } } }
/// Passwords go in the Keychain (macrdp-mcp set-password), or in
/// MACRDP_PASSWORD for every host.
enum Config {
    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("macrdp-mcp", isDirectory: true)
    }

    static var file: URL { directory.appendingPathComponent("config.json") }

    static func load() -> JSONObject {
        guard let d = try? Data(contentsOf: file),
              let o = try? JSONSerialization.jsonObject(with: d) as? JSONObject else { return [:] }
        return o
    }

    static func host(_ alias: String) -> JSONObject? {
        (load()["hosts"] as? JSONObject)?[alias] as? JSONObject
    }

    static var defaultUser: String {
        load().string("user") ?? ProcessInfo.processInfo.environment["MACRDP_USER"] ?? NSUserName()
    }
}

enum Keychain {
    static let service = "macrdp"

    static func account(host: String, user: String) -> String { "\(user)@\(host)" }

    static func password(host: String, user: String) -> String? {
        for acct in [account(host: host, user: user), host] {
            let q: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service,
                                      kSecAttrAccount: acct, kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]
            var out: CFTypeRef?
            if SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data,
               let s = String(data: d, encoding: .utf8) {
                return s
            }
        }
        return nil
    }

    static func save(host: String, user: String, password: String) -> OSStatus {
        let acct = account(host: host, user: user)
        let base: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: acct]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData] = Data(password.utf8)
        add[kSecAttrLabel] = "macrdp \(acct)"
        return SecItemAdd(add as CFDictionary, nil)
    }
}
