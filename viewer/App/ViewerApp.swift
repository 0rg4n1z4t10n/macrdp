// macrdp viewer: the app (iPhone, iPad and Mac). A list of the Macs running
// macrdp nearby, the connection settings, then the Mac's screen.

import Network
import SwiftUI

@main
enum Main {
    static func main() {
        #if os(macOS)
        // The same program shows a single remote app (Apps/RemoteAppBundle.swift).
        if let config = RemoteAppBundle.current() { RemoteAppRunner.run(config) }
        #endif
        MacrdpViewerApp.main()
    }
}

struct MacrdpViewerApp: App {
    @StateObject private var model = ViewerModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
        }
        #if os(macOS)
        .defaultSize(width: 1280, height: 800)
        #endif
    }
}

struct RootView: View {
    @EnvironmentObject var model: ViewerModel
    #if os(macOS)
    @StateObject private var apps = AppsModel()
    #endif

    var body: some View {
        #if os(macOS)
        if apps.connected {
            NavigationStack { AppsView(model: apps) { apps.disconnect() } }
        } else {
            desktop.environmentObject(apps)
        }
        #else
        desktop
        #endif
    }

    private var desktop: some View {
        Group {
            if case .asking(let code, let until, let accepted) = model.phase {
                AskingView(code: code, until: until, confirm: accepted ? { model.sameCode() } : nil) { model.disconnect() }
            } else if model.phase == .connected || model.phase == .connecting {
                ScreenView()
            } else {
                ConnectView()
            }
        }
        .onAppear { model.startBrowsing() }
    }
}

struct ConnectView: View {
    @EnvironmentObject var model: ViewerModel
    @AppStorage("host") private var host = ""
    @AppStorage("port") private var port = 3399
    @AppStorage("user") private var user = ""
    @AppStorage("codec") private var codec = Int(ViewerCodec.auto.rawValue)
    @AppStorage("fps") private var fps = 60
    @AppStorage("size") private var size = PictureSize.fit.rawValue
    @AppStorage("showStats") private var showStats = true
    @AppStorage("signIn") private var signIn = SignIn.password
    @AppStorage("askAs") private var askAs = Person.name
    @AppStorage(ViewerMode.settingsKey) private var startMode = Int(ViewerMode.control.rawValue)
    #if os(macOS)
    @EnvironmentObject var apps: AppsModel
    @AppStorage("singleApps") private var singleApps = false
    @AppStorage(SwipesFor.key) private var swipesFor = SwipesFor.remoteInFullScreen.rawValue
    @State private var swipesAllowed = SwipeTap.allowed
    #endif
    @State private var password = ""
    @State private var bonjourName: String?

    var body: some View {
        NavigationStack {
            Form {
                if case .failed(let why) = model.phase {
                    Section {
                        Text(why).foregroundStyle(.red)
                        if model.changedCertificate != nil {
                            Button("Trust the Mac's new certificate and connect") { connect(trustNew: true) }
                        }
                    }
                }
                if !model.macs.isEmpty {
                    Section("Macs nearby") {
                        ForEach(model.macs) { mac in
                            Button {
                                bonjourName = mac.name
                                host = ""
                                loadPassword()
                            } label: {
                                HStack {
                                    Image(systemName: "desktopcomputer")
                                    Text(mac.name)
                                    Spacer()
                                    if bonjourName == mac.name { Image(systemName: "checkmark") }
                                }
                            }
                        }
                    }
                }
                Section("Mac") {
                    TextField("Address (or pick a Mac above)", text: $host)
                        .onChange(of: host) { _, new in if !new.isEmpty { bonjourName = nil } }
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                        .autocorrectionDisabled()
                    TextField("Port", value: $port, format: .number.grouping(.never))
                    if canAsk {
                        Picker("Sign in", selection: $signIn) {
                            ForEach(SignIn.allCases) { s in Text(s.label).tag(s) }
                        }
                    }
                    if asks {
                        TextField("Your name, for them to see", text: $askAs)
                            .autocorrectionDisabled()
                        Text("Someone has to be at that Mac to accept. Its macrdp takes requests once they turn on Let People Ask to Connect in its menu.")
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        TextField("User name on the Mac", text: $user)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .autocorrectionDisabled()
                        SecureField("Password", text: $password)
                    }
                }
                Section {
                    Picker("Start by", selection: $startMode) {
                        Text("Controlling it").tag(Int(ViewerMode.control.rawValue))
                        Text("Pointing things out to who uses it").tag(Int(ViewerMode.guide.rawValue))
                        Text("Only watching").tag(Int(ViewerMode.watch.rawValue))
                    }
                }
                #if os(macOS)
                Section {
                    Picker("Show", selection: $singleApps) {
                        Text("The whole screen, in one window").tag(false)
                        Text("Single apps, in windows of their own").tag(true)
                    }
                    .pickerStyle(.radioGroup)
                }
                if !singleApps {
                    Section {
                        Picker("Swipes for Spaces and Mission Control go to", selection: $swipesFor) {
                            ForEach(SwipesFor.allCases) { s in Text(s.label).tag(s.rawValue) }
                        }
                        if swipesFor != SwipesFor.thisMac.rawValue, !swipesAllowed {
                            LabeledContent("For that, macOS asks you to allow macrdp Viewer under Accessibility.") {
                                Button("Allow…") { SwipeTap.ask() }
                            }
                            .font(.callout)
                        }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                        swipesAllowed = SwipeTap.allowed
                    }
                }
                #endif
                Section("Picture") {
                    Picker("Video", selection: $codec) {
                        ForEach(ViewerCodec.allCases) { c in Text(c.label).tag(Int(c.rawValue)) }
                    }
                    Picker("Frames per second", selection: $fps) {
                        Text("30").tag(30)
                        Text("60").tag(60)
                        Text("120").tag(120)
                    }
                    Picker("Size", selection: $size) {
                        ForEach(PictureSize.allCases) { s in Text(s.label).tag(s.rawValue) }
                    }
                    Toggle("Show speed and latency", isOn: $showStats)
                }
                Section {
                    Button(model.phase == .connecting ? "Connecting…" : "Connect") { connect(trustNew: false) }
                        .disabled(target == nil || model.phase == .connecting)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("macrdp")
            .onAppear(perform: loadPassword)
        }
    }

    /// Not for single apps: the person there would not see what goes on in them.
    private var canAsk: Bool {
        #if os(macOS)
        return !singleApps
        #else
        return true
        #endif
    }

    private var asks: Bool { canAsk && signIn == .ask }

    private var target: (String, Bool)? {
        if let b = bonjourName { return (b, true) }
        let h = host.trimmingCharacters(in: .whitespaces)
        return h.isEmpty ? nil : (h, false)
    }

    private var account: String? {
        target.map { ($0.1 ? "bonjour:" : "") + $0.0 + "|" + user }
    }

    private func loadPassword() {
        if let a = account, let p = Keychain.password(for: a) { password = p }
    }

    private func connect(trustNew: Bool) {
        guard let t = target else { return }
        let (name, bonjour) = t
        if !asks, let a = account { Keychain.save(password, for: a) }
        var o = ViewerOptions()
        o.user = user
        o.password = password
        if asks { o.askAs = askAs.trimmingCharacters(in: .whitespaces) }
        o.codec = ViewerCodec(rawValue: UInt8(codec)) ?? .auto
        o.fps = fps
        o.trustNewCertificate = trustNew
        o.mode = ViewerMode(rawValue: UInt8(clamping: startMode)) ?? .control
        o.name = Person.name
        let box = Screen.pixelSize
        switch PictureSize(rawValue: size) ?? .fit {
        case .fit: (o.maxWidth, o.maxHeight) = (Int(box.width), Int(box.height))
        case .half: (o.maxWidth, o.maxHeight) = (Int(box.width / 2), Int(box.height / 2))
        case .full: (o.maxWidth, o.maxHeight) = (0, 0)
        }
        model.changedCertificate = nil
        #if os(macOS)
        if singleApps {
            let c = RemoteAppConfig(host: name, port: UInt16(clamping: port), bonjour: bonjour, user: user, password: password,
                                    app: "", name: "", codec: UInt8(clamping: codec), fps: fps, mode: o.mode)
            model.phase = .idle
            apps.connect(c, trustNewCertificate: trustNew) { why, certificate in
                model.changedCertificate = certificate
                model.phase = .failed(why)
            }
            return
        }
        #endif
        model.connect(host: name, port: UInt16(clamping: port), bonjour: bonjour, options: o)
    }
}

struct StatsOverlay: View {
    let stats: ViewerStats?
    var body: some View {
        if let s = stats {
            VStack(alignment: .leading, spacing: 2) {
                Text(String(format: "%.0f ms  (95%%: %.0f ms)", s.latencyMs, s.latencyP95Ms)).bold()
                if s.clockLatencyMs > 0 {
                    Text(String(format: "clock: screen to here %.0f ms (95%%: %.0f)", s.clockLatencyMs, s.clockLatencyP95Ms))
                }
                Text(String(format: "%.0f fps  %.1f Mbit/s  %@", s.fps, s.mbps, s.codec.shortName))
                Text(String(format: "encode %.1f  network %.1f  decode %.1f ms", s.encodeMs, s.networkMs, s.decodeMs))
                Text(String(format: "%d×%d  ping %.1f ms", s.width, s.height, s.rttMs))
                Text(s.udp.map { String(format: "UDP, %.1f%% lost", $0.lossRate * 100) } ?? "TCP")
            }
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.white)
            .padding(6)
            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 6))
            .padding(8)
            .allowsHitTesting(false)
        }
    }
}

/// Watch, point things out or control, as far as the remote Mac allows it.
struct ModeMenu<Face: View>: View {
    @ObservedObject var model: ViewerModel
    @ViewBuilder let face: () -> Face

    var body: some View {
        Menu {
            ForEach(ViewerMode.allCases.reversed()) { m in
                Button { model.setMode(m) } label: {
                    if m == model.mode { Label(m.label, systemImage: "checkmark") } else { Text(m.label) }
                }
                .disabled(!model.allows(m))
            }
        } label: { face() }
    }
}

struct ScreenView: View {
    @EnvironmentObject var model: ViewerModel
    @AppStorage("showStats") private var showStats = true
    #if os(macOS)
    @AppStorage(SwipesFor.key) private var swipesFor = SwipesFor.remoteInFullScreen.rawValue
    #endif

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()
            RemoteScreen(model: model, mode: model.mode)
                .ignoresSafeArea()
            if model.phase == .connecting {
                ProgressView("Connecting…").tint(.white).foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if showStats { StatsOverlay(stats: model.stats) }
            if let notice = model.notice {
                Text(notice)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.black.opacity(0.7), in: Capsule())
                    .padding(.top, 14)
                    .frame(maxWidth: .infinity)
                    .allowsHitTesting(false)
            }
            #if os(iOS)
            ScreenControls()
            #endif
        }
        #if os(iOS)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .defersSystemGestures(on: .all)
        #endif
        #if os(macOS)
        .toolbar {
            ToolbarItem {
                ModeMenu(model: model) { Label(model.mode.doing, systemImage: model.mode.symbol).labelStyle(.titleAndIcon) }
                    .help("Control that Mac, point things out to the person using it, or only watch")
            }
            ToolbarItem {
                Picker("Swipes for Spaces and Mission Control go to", selection: $swipesFor) {
                    ForEach(SwipesFor.allCases) { s in Text("Swipes: " + s.label).tag(s.rawValue) }
                }
                .help("Which Mac your swipes between spaces and for Mission Control work on")
            }
            ToolbarItem {
                Button("Copy the Numbers") { model.copySummary() }
                    .help("Copies the last minute's latency, frame rate and bit rate")
            }
            ToolbarItem {
                Button("Disconnect") { model.disconnect() }
            }
        }
        .navigationTitle(model.welcome?.hostName ?? "macrdp")
        #endif
    }
}
