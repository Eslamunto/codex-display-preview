import SwiftUI

struct SettingsView: View {
    @ObservedObject var studio: Studio
    @State private var broker = ""
    @State private var secret = ""
    @State private var proxy = false
    @State private var failure: String?
    @State private var removeLocal = false
    @State private var busy = false
    #if DEBUG
        @State private var checkingGlasses = false
    #endif
    @Environment(\.dismiss) var dismiss

    var body: some View {
        DetailSheet(title: "Settings") {
            Form {
                mac
                eyewear
                Section {
                    Toggle("Read Codex answers aloud", isOn: $studio.spoken)
                    Toggle("Require headphones", isOn: $studio.useHeadset).disabled(studio.calling)
                } header: {
                    Text("Audio")
                } footer: {
                    Text(
                        "Glasses mode requires a headset. If the headset changes or audio is interrupted, check the output and tap Read aloud to hear the answer."
                    )
                }
                live
                Section("Testing") {
                    #if DEBUG
                        Button {
                            checkingGlasses = true
                        } label: {
                            Label("Run glasses check", systemImage: "eyeglasses")
                        }
                        .disabled(
                            studio.calling || studio.finder.active || studio.desk.pending || studio.speech.requesting
                                || studio.speech.listening || studio.speech.speaking
                        )
                        .sheet(isPresented: $checkingGlasses) {
                            GlassesCheck(glasses: studio.glasses)
                        }
                    #endif
                    NavigationLink {
                        FieldReportView(log: studio.log)
                    } label: {
                        Label("Field tests", systemImage: "chart.xyaxis.line")
                    }.accessibilityIdentifier("fieldTests")
                    NavigationLink {
                        PrivacyView()
                    } label: {
                        Label("Data and privacy", systemImage: "lock.shield")
                    }
                    LabeledContent("Build", value: "0.1.0 (\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "–")) · DAT 1.2.0")
                    LabeledContent("Glasses transport", value: FieldLog.Transport.build.rawValue)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                studio.pairing.code = ""
                secret = ""
            }
            .onAppear {
                #if targetEnvironment(simulator)
                    if studio.pairing.address.isEmpty && studio.pairing.warning == nil && studio.desk.credential == nil {
                        studio.pairing.address = "http://127.0.0.1:8787"
                    }
                #endif
            }
            .alert("Connection", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("OK") { failure = nil }
            } message: {
                Text(failure ?? "")
            }
            .confirmationDialog("Remove locally without revoking?", isPresented: $removeLocal) {
                Button("Forget on this phone", role: .destructive) {
                    action {
                        try await studio.desk.forget(localOnly: true)
                        if studio.livePath { try studio.forgetLive() }
                    }
                }
            } message: {
                Text("The Mac may still have an active session. Type revoke in the Mac terminal before pairing again.")
            }
        }
    }

    @ViewBuilder private var mac: some View {
        Section {
            if let auth = studio.desk.credential {
                LabeledContent("Mac", value: auth.endpoint.origin.host ?? "Paired")
                if studio.desk.waitingForMac {
                    ProgressView("Checking Mac…")
                } else {
                    Label(
                        studio.desk.connected ? "Connected" : "Unavailable",
                        systemImage: studio.desk.connected ? "checkmark.circle" : "wifi.slash"
                    )
                    .foregroundStyle(studio.desk.connected ? Color.sea : .orange)
                }
                if let problem = studio.desk.problem { WarningLine(message: problem) }
                if !studio.desk.projects.isEmpty {
                    Picker(
                        "Project", selection: Binding(get: { studio.desk.selected }, set: { studio.selectProject($0) })
                    ) {
                        ForEach(studio.desk.projects) { p in Text(p.name).tag(p.id) }
                    }.disabled(studio.desk.pending)
                }
                Button("Reconnect") { Task { await studio.desk.refresh() } }
                    .disabled(busy || studio.desk.checking || studio.desk.busy)
                Button("Revoke pairing", role: .destructive) {
                    action {
                        try await studio.desk.forget()
                        if studio.livePath { try studio.forgetLive() }
                    }
                }.disabled(busy || studio.desk.checking || studio.desk.busy)
                if !studio.desk.connected && !studio.desk.waitingForMac {
                    Button("Forget locally", role: .destructive) { removeLocal = true }.disabled(busy)
                }
            } else {
                TextField("Mac address", text: $studio.pairing.address).urlInput().accessibilityIdentifier("address")
                    .disabled(busy || studio.desk.checking)
                if let warning = studio.pairing.warning {
                    WarningLine(message: warning)
                } else if let suffix = studio.pairing.fingerprint {
                    Text("Check the fingerprint ends in " + suffix).font(.caption.monospaced())
                } else if !studio.pairing.address.isEmpty,
                    let error = PairDetails.destinationError(studio.pairing.address) {
                    WarningLine(message: error)
                }
                SecureField("8-digit pairing code", text: $studio.pairing.code)
                    .keyboardType(.numberPad).textContentType(.oneTimeCode).accessibilityIdentifier("code")
                    .disabled(busy || studio.desk.checking)
                Button {
                    let revision = studio.pairing.revision
                    action {
                        try await studio.pairMac(revision: revision)
                        if studio.desk.connected { dismiss() }
                    }
                } label: {
                    if busy { ProgressView() } else { Label("Pair with Mac", systemImage: "desktopcomputer") }
                }
                .disabled(busy || studio.calling || studio.desk.checking || !studio.pairing.ready)
                .accessibilityIdentifier("pair")
            }
        } header: {
            Text("Codex on Mac")
        } footer: {
            if studio.desk.credential == nil {
                Text(
                    "Scan the Mac’s QR with iPhone Camera or paste its full address. Check the fingerprint on the Mac, then enter the one-time code. Use the same Wi-Fi or a private tunnel."
                )
            } else {
                Text("Revoking ends this phone’s Mac sessions. Restarting the bridge requires a new pairing.")
            }
        }
    }

    @ViewBuilder private var eyewear: some View {
        Section {
            let waiting = studio.glasses.waitingToConnect
            Text(waiting ? "Waiting for you to connect" : studio.glasses.status).accessibilityIdentifier("glassesState")
            if waiting {
                Button("Connect glasses") { studio.glasses.configure() }
                    .accessibilityIdentifier("connectPairedGlasses")
            } else if !studio.glasses.registered {
                Button("Connect with Meta AI") {
                    UserDefaults.standard.set(true, forKey: "glassesSetUp")
                    Task { await studio.glasses.register() }
                }
            } else {
                LabeledContent("Compatibility", value: studio.glasses.firmware)
                if let battery = studio.glasses.battery { LabeledContent("Battery", value: "\(battery)%") }
                Button("Check firmware in Meta AI") { Task { await studio.glasses.openFirmwareUpdate() } }
                Button("Update glasses app") { Task { await studio.glasses.openGlassesAppUpdate() } }
            }
            Toggle("Reconnect glasses on launch", isOn: $studio.reconnectGlasses)
                .accessibilityIdentifier("autoConnectGlasses")
            if !studio.reconnectGlasses {
                Text("From the next launch, choose Glasses to connect. Pairing and existing Meta diagnostics stay on this phone.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Toggle("Show replies in the lens", isOn: $studio.lensEnabled)
            if studio.glasses.connected {
                Button("Test lens") {
                    Task { await studio.glasses.show(title: "Codex Display", text: "Your display is connected.") }
                }.accessibilityIdentifier("testLens")
                if studio.glasses.lensInUse { Button("Clear lens") { studio.clearLens() } }
            }
            #if targetEnvironment(simulator)
                if studio.glasses.mockDisplay == nil {
                    Button("Simulate Ray-Ban Display") { Task { await studio.glasses.enableMock() } }
                        .accessibilityIdentifier("simulate")
                } else if let view = studio.glasses.mockDisplay {
                    #if DEBUG
                        if studio.isDisplaySimulator {
                            Button("Preview sample threads") { studio.showPreviewThreads() }
                                .disabled(!studio.canBrowseThreads)
                            Button("Preview with mock Neural Band") { studio.showPreviewThreads(band: true) }
                                .disabled(!studio.canBrowseThreads)
                        }
                    #endif
                    MockPanel(view: view).frame(height: 180).clipShape(RoundedRectangle(cornerRadius: 16))
                }
            #endif
        } header: {
            Text("Meta Ray-Ban Display")
        } footer: {
            Text(
                "Pair in Meta AI, enable its Developer Mode and authorize this app. Start the camera again when you return. Capture stops in the background."
            )
        }
    }

    @ViewBuilder private var live: some View {
        Section {
            if let auth = studio.liveAuth {
                LabeledContent("Server", value: auth.endpoint.origin.host ?? "Saved")
                LabeledContent("Route", value: studio.livePath ? "Via paired Mac" : "Independent")
                Button("Check device token without starting a call") {
                    action { try await studio.checkLiveAuthorization() }
                }.disabled(busy || studio.calling || studio.settingUpLive)
                if studio.liveTokenChecked {
                    Label("Device token accepted. No call started. OpenAI billing and access weren’t tested.",
                          systemImage: "checkmark.circle").font(.footnote).foregroundStyle(Color.sea)
                }
                Button("Remove Live connection", role: .destructive) {
                    action { try studio.forgetLive() }
                }.disabled(busy)
            } else {
                if studio.desk.credential != nil {
                    Toggle("Use paired Mac as gateway", isOn: $proxy)
                    if studio.settingUpLive {
                        ProgressView("Checking USB setup…")
                    } else {
                        Text("For setup without a clipboard, connect by cable and open Set up Live via USB on your paired Tailscale Mac.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if !proxy { TextField("https://your-live-server", text: $broker).urlInput() }
                SecureField("Live device token", text: $secret).textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Save Live connection") {
                    action {
                        try studio.connectLive(address: broker, token: secret, throughMac: proxy)
                        secret = ""
                    }
                }.disabled(secret.isEmpty || (!proxy && broker.isEmpty))
            }
        } header: {
            Text("Live voice and video")
        } footer: {
            Text(
                "Use only a device token issued by your Live server. Keep the OpenAI API key on the server. An independent server can start calls while your Mac sleeps."
            )
        }
    }
    private func action(_ block: @escaping @MainActor () async throws -> Void) {
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do { try await block() } catch { failure = error.localizedDescription }
        }
    }
}

extension View {
    fileprivate func urlInput() -> some View {
        self.textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
    }
}
private struct MockPanel: UIViewRepresentable {
    let view: UIView
    func makeUIView(context: Context) -> UIView { view }
    func updateUIView(_ uiView: UIView, context: Context) {}
}
private struct PrivacyView: View {
    var body: some View {
        List {
            Section("Private preview") {
                Text(
                    "Camera preview, dictation and text recognition run on this phone. A selected frame stays in memory until you send, replace or remove it. Changing the camera or leaving the app clears the preview."
                )
            }
            Section("Codex") {
                Text(
                    "A reviewed request sends the chosen frame and text to the paired Mac. Codex receives this and relevant project content. The Mac retains completed tasks briefly in memory and reuses project context until revocation or restart. Only an approved draft is saved to your project."
                )
            }
            Section("Live") {
                Text(
                    "Live sends audio, optional video and any explicitly shared task result to OpenAI. The server handles authorization. Each call ends after five minutes. Stop sharing to release the camera. End the call to stop audio."
                )
            }
            Section("Data on your phone") {
                Text(
                    "Device credentials live in Keychain. The phone keeps preferences and a pending task ID with checksums to verify the project, action and draft after restart. New pairings also check that the task belongs to this connection. The recovery record contains no question, image or draft text. Provider retention policies apply separately."
                )
            }
            Section("Field reports") {
                Text(
                    "Share completed trials sends a text copy of all listed trials and their comparison. Sharing keeps the reports in memory. Use Clear reports in Field tests to remove them from the app. Copies you shared stay with their recipients."
                ).accessibilityIdentifier("reportPrivacy")
            }
            Section("Glasses diagnostics") {
                Text(
                    "This app opts out of Meta SDK analytics and crash reporting. The toolkit can still keep separate diagnostic files on this phone. Clear reports leaves those files alone. Field reports exclude SDK logs."
                ).accessibilityIdentifier("datPrivacy")
            }
        }.navigationTitle("Data and privacy").navigationBarTitleDisplayMode(.inline)
    }
}
