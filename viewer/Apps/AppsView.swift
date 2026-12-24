// macrdp viewer: the remote Mac's apps, to open each in windows of its own here.

#if os(macOS)
import AppKit
import SwiftUI

struct RemoteApp: Identifiable, Hashable {
    let bundleId: String
    let name: String
    let path: String
    let running: Bool
    var id: String { bundleId }
}

final class AppsModel: ObservableObject {
    @Published var apps: [RemoteApp] = []
    @Published var icons: [String: NSImage] = [:]
    @Published var error: String?
    @Published var host = ""
    @Published var connected = false

    private(set) var config: RemoteAppConfig?
    private var session: RemoteAppSession?
    private var pngs: [String: Data] = [:]

    func connect(_ config: RemoteAppConfig, trustNewCertificate: Bool, failed: @escaping (String, String?) -> Void) {
        disconnect()
        self.config = config
        error = nil
        var o = RemoteAppSession.Options()
        o.user = config.user
        o.password = config.password ?? ""
        o.trustNewCertificate = trustNewCertificate
        let s = RemoteAppSession(endpoint: config.endpoint, hostKey: config.hostKey, options: o)
        s.onWelcome = { [weak self] w in
            self?.host = w.hostName
            self?.connected = true
            self?.reload()
        }
        s.onClose = { [weak self, weak s] message in
            guard let self, self.session === s else { return }
            self.session = nil
            self.connected = false
            failed(message ?? "The connection closed.", s?.changedCertificate)
        }
        session = s
        s.start()
    }

    func disconnect() {
        let s = session
        session = nil
        s?.stop()
        connected = false
        apps = []
    }

    func reload() {
        session?.request("apps.list") { [weak self] result in
            guard case .success(let (json, _)) = result else { return }
            let list = (json["apps"] as? [[String: Any]] ?? []).compactMap { a -> RemoteApp? in
                guard let id = a["bundleId"] as? String, let name = a["name"] as? String else { return nil }
                return RemoteApp(bundleId: id, name: name, path: a["path"] as? String ?? "", running: a["running"] as? Bool ?? false)
            }
            DispatchQueue.main.async { self?.apps = list }
        }
    }

    func loadIcon(_ app: RemoteApp) {
        guard icons[app.id] == nil else { return }
        fetchIcon(app, size: 128) { [weak self] png in
            if let png, let image = NSImage(data: png) { self?.icons[app.id] = image }
        }
    }

    private func fetchIcon(_ app: RemoteApp, size: Int, done: @escaping (Data?) -> Void) {
        guard let session else { return done(nil) }
        session.request("apps.icon", ["path": app.path, "size": size]) { result in
            var png: Data?
            if case .success(let (_, bytes)) = result { png = bytes }
            DispatchQueue.main.async { done(png) }
        }
    }

    func open(_ app: RemoteApp) {
        guard var c = config else { return }
        c.app = app.bundleId
        c.name = app.name
        c.certificate = CertificateStore.fingerprint(for: c.hostKey)
        fetchIcon(app, size: 512) { [weak self] png in
            do { try RemoteAppBundle.launch(c, icon: png) }
            catch { self?.error = "\(app.name) could not be opened: \(error.localizedDescription)" }
        }
    }
}

struct AppsView: View {
    @ObservedObject var model: AppsModel
    let close: () -> Void
    @State private var search = ""

    private var shown: [RemoteApp] {
        let list = search.isEmpty ? model.apps : model.apps.filter { $0.name.localizedCaseInsensitiveContains(search) }
        return list.filter(\.running) + list.filter { !$0.running }
    }

    var body: some View {
        ScrollView {
            if let e = model.error { Text(e).foregroundStyle(.red).padding(.top) }
            if model.apps.isEmpty { ProgressView().padding(40) }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 12)], spacing: 16) {
                ForEach(shown) { app in
                    Button { model.open(app) } label: {
                        VStack(spacing: 6) {
                            Group {
                                if let i = model.icons[app.id] { Image(nsImage: i).resizable() } else { Color.clear }
                            }
                            .frame(width: 64, height: 64)
                            Text(app.name).font(.callout).lineLimit(2).multilineTextAlignment(.center)
                            Circle().fill(.secondary).frame(width: 4, height: 4).opacity(app.running ? 1 : 0)
                        }
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(app.running ? "Open on \(model.host) now" : "Opens on \(model.host)")
                    .onAppear { model.loadIcon(app) }
                }
            }
            .padding(20)
        }
        .searchable(text: $search, prompt: "Apps on \(model.host)")
        .navigationTitle("Apps on \(model.host)")
        .toolbar {
            ToolbarItem { Button("Reload", systemImage: "arrow.clockwise") { model.reload() } }
            ToolbarItem { Button("Done", action: close) }
        }
    }
}
#endif
