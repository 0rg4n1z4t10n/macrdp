// macrdp viewer: waiting for the person at the Mac to accept.

import SwiftUI
#if os(iOS)
import UIKit
#endif

enum SignIn: String, CaseIterable, Identifiable {
    case password, ask
    var id: String { rawValue }
    var label: String { self == .password ? "Use the password" : "Ask the person there" }
}

struct AskingView: View {
    let code: String
    let until: Date
    /// Set once the person there accepted, on a Mac whose certificate is not known here yet: anyone could
    /// have said so, but only the right Mac shows the same code.
    let confirm: (() -> Void)?
    let cancel: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            if code.isEmpty {
                ProgressView("Connecting…")
                Button("Cancel", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
            } else {
                question
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if os(iOS)
        .onAppear(perform: stayConnected)
        .onDisappear(perform: rest)
        #endif
    }

    @ViewBuilder private var question: some View {
        Text(confirm == nil ? "Asking to connect" : "Accepted. Was it the same code?").font(.title2.bold())
        Text(code)
            .font(.system(size: 52, weight: .semibold, design: .rounded).monospacedDigit())
            .textSelection(.enabled)
            .accessibilityLabel(code.map(String.init).joined(separator: " "))
        Text(confirm == nil
            ? "The person at the Mac sees a popup with a code. Compare it with this one: if theirs is different, they should decline."
            : "You are connecting to this Mac for the first time. Continue only if the person there saw this code.")
            .multilineTextAlignment(.center)
            .foregroundStyle(.secondary)
            .frame(maxWidth: 380)
        if let confirm {
            Button("Yes, the Same", action: confirm).buttonStyle(.borderedProminent)
            Button("No, or I Don't Know", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Waiting for an answer, up to") + Text(" ") + Text(timerInterval: Date.now...max(until, .now), countsDown: true).monospacedDigit()
            }
            .foregroundStyle(.secondary)
            Button("Cancel", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
        }
    }

    #if os(iOS)
    @State private var background = UIBackgroundTaskIdentifier.invalid

    /// The code is often sent from another app: the connection has to last while that one is in front.
    private func stayConnected() {
        background = UIApplication.shared.beginBackgroundTask { rest() }
    }

    private func rest() {
        if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
        background = .invalid
    }
    #endif
}
