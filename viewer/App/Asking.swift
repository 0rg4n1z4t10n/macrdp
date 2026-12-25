// macrdp viewer: waiting for the person at the Mac to accept.

import SwiftUI
#if os(iOS)
import UIKit
#endif

enum SignIn: String, CaseIterable, Identifiable {
    case password, ask
    var id: String { rawValue }
    var label: String { self == .password ? "Use the password" : "Ask the person there" }

    static var defaultName: String {
        #if os(iOS)
        UIDevice.current.name
        #else
        NSFullUserName()
        #endif
    }
}

struct AskingView: View {
    let code: String
    let until: Date
    let cancel: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            Text("Asking to connect").font(.title2.bold())
            Text(code)
                .font(.system(size: 52, weight: .semibold, design: .rounded).monospacedDigit())
                .textSelection(.enabled)
                .accessibilityLabel(code.map(String.init).joined(separator: " "))
            Text("The person at the Mac sees a popup with a code. Read them this one: if theirs is different, they should decline.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 380)
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Waiting for an answer, up to") + Text(" ") + Text(timerInterval: Date.now...max(until, .now), countsDown: true).monospacedDigit()
            }
            .foregroundStyle(.secondary)
            Button("Cancel", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
