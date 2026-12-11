import SwiftUI
import VisionKit

/// First screen when Omni isn't connected to a Mac: scan Omni Connect's code, or sign in with the Mac's
/// address and the password set in Omni Connect. (An older pair link still works under "More ways".)
struct PairView: View {
    @Environment(AppModel.self) private var app
    @State private var address = UserDefaults.standard.string(forKey: "lastMacAddress") ?? ""
    @State private var password = ""
    @State private var link = ""
    @State private var error: String?
    @State private var busy = false
    @State private var scanning = false
    @State private var moreWays = false
    @State private var hosting = false
    @FocusState private var field: Field?
    private enum Field { case address, password }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                Image("Omni").resizable().interpolation(.high).scaledToFit()
                    .frame(width: 84, height: 84)
                    .clipShape(RoundedRectangle(cornerRadius: 19, style: .continuous))
                    .padding(.top, 40)
                VStack(spacing: 6) {
                    Text("Connect to your Mac").font(.title.bold())
                    Text(macText)
                        .multilineTextAlignment(.center).foregroundStyle(.secondary)
                }

                #if targetEnvironment(macCatalyst)
                // A Mac can be the host itself (it runs your AI and phones connect to it), or a remote for another Mac.
                Button { useThisMac() } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "desktopcomputer").font(.title2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Use this Mac").font(.headline)
                            Text("Run Omni here. Your phone and other Macs connect to it.").font(.caption).opacity(0.75)
                        }
                        Spacer()
                        if hosting { ProgressView() }
                    }
                    .padding(.vertical, 6).padding(.horizontal, 4)
                }
                .buttonStyle(.filled)
                .disabled(hosting)
                .accessibilityIdentifier("use-this-mac")

                HStack { line; Text("or control another Mac").font(.footnote).foregroundStyle(.secondary); line }
                #endif
                #if !targetEnvironment(macCatalyst)
                Button { scanning = true } label: {
                    Label("Scan the code on your Mac", systemImage: "qrcode.viewfinder").frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.filled)
                .accessibilityIdentifier("scan-code")

                HStack { line; Text("or sign in").font(.footnote).foregroundStyle(.secondary); line }
                #endif

                VStack(spacing: 10) {
                    TextField("Mac address (e.g. my-mac)", text: $address)
                        .textContentType(.URL).keyboardType(.URL)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .focused($field, equals: .address).submitLabel(.next)
                        .onSubmit { field = .password }
                        .padding(14).background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                        .accessibilityIdentifier("mac-address")
                    SecureField("Password", text: $password)
                        .textContentType(.password)
                        .focused($field, equals: .password).submitLabel(.go)
                        .onSubmit { signIn() }
                        .padding(14).background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                        .accessibilityIdentifier("mac-password")
                }
                Button { signIn() } label: {
                    Group { if busy { ProgressView() } else { Text("Sign in") } }.frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.filled)
                .disabled(busy || address.isEmpty || password.isEmpty)
                .accessibilityIdentifier("sign-in")

                if let e = error ?? app.signInError {
                    Text(e).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center)
                }

                Text("The address and password are shown in Omni Connect › Settings on the Mac.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)

                DisclosureGroup("More ways to connect", isExpanded: $moreWays) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Paste a pair link from the Mac:").font(.footnote).foregroundStyle(.secondary)
                        TextField("clauderemote://pair?…", text: $link)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .padding(12).background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                        Button("Connect") { if !app.pair(with: link) { error = "That link doesn't have a key or code in it." } }
                            .disabled(link.isEmpty)
                    }
                    .padding(.top, 8)
                }
                .font(.subheadline)
                .tint(.secondary)
            }
            .padding(24)
            .frame(maxWidth: 460)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        #if targetEnvironment(macCatalyst)
        .task { if ProcessInfo.processInfo.arguments.contains("-useThisMac") { useThisMac() } }   // testing
        #endif
        .sheet(isPresented: $scanning) {
            CodeScanner { text in
                scanning = false
                if !app.pair(with: text) { error = "That isn't an Omni Connect code." }
            }
            .ignoresSafeArea()
        }
    }

    #if targetEnvironment(macCatalyst)
    private func useThisMac() {
        hosting = true; error = nil
        Task { error = await app.useThisMac(); hosting = false }
    }
    #endif

    private var macText: LocalizedStringKey {
        #if targetEnvironment(macCatalyst)
        "Use this Mac, or sign in to the Mac that runs Omni Connect. Both need Tailscale turned on."
        #else
        "Open **Omni Connect** on your Mac. Both need Tailscale turned on."
        #endif
    }

    private var line: some View { Rectangle().fill(Color.secondary.opacity(0.3)).frame(height: 0.5) }

    private func signIn() {
        guard !busy, !address.isEmpty, !password.isEmpty else { return }
        busy = true; error = nil; app.signInError = nil
        UserDefaults.standard.set(address, forKey: "lastMacAddress")
        Task {
            error = await app.signIn(address: address, password: password)
            busy = false
            if error == nil { password = "" }
        }
    }
}

/// The camera, reading Omni Connect's QR code (clauderemote://pair?u=…&c=…).
struct CodeScanner: View {
    let found: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack(alignment: .top) {
            #if !targetEnvironment(macCatalyst)
            if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
                Scanner(found: found)
            } else {
                ContentUnavailableView("Camera not available", systemImage: "camera",
                                       description: Text("Point this phone's Camera app at the code on the Mac instead, then tap the Omni link."))
            }
            #else
            ContentUnavailableView("No camera here", systemImage: "camera",
                                   description: Text("Sign in with the Mac's address and password instead."))
            #endif
            HStack {
                Text("Point at the code in Omni Connect").font(.headline)
                Spacer()
                Button("Cancel") { dismiss() }
            }
            .padding()
            .background(.ultraThinMaterial)
        }
    }

    #if !targetEnvironment(macCatalyst)
    private struct Scanner: UIViewControllerRepresentable {
        let found: (String) -> Void
        func makeUIViewController(context: Context) -> DataScannerViewController {
            let vc = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], qualityLevel: .balanced,
                                               isHighlightingEnabled: true)
            vc.delegate = context.coordinator
            try? vc.startScanning()
            return vc
        }
        func updateUIViewController(_ vc: DataScannerViewController, context: Context) {}
        func makeCoordinator() -> Coordinator { Coordinator(found: found) }

        final class Coordinator: NSObject, DataScannerViewControllerDelegate {
            let found: (String) -> Void
            var done = false
            init(found: @escaping (String) -> Void) { self.found = found }
            func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
                guard !done else { return }
                for case .barcode(let b) in items {
                    if let v = b.payloadStringValue, v.hasPrefix("clauderemote://") {
                        done = true
                        scanner.stopScanning()
                        found(v)
                        return
                    }
                }
            }
        }
    }
    #endif
}
