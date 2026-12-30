import SwiftUI
import AVFoundation
import Speech

struct ThreadsEntry: Identifiable {
    let id = UUID()
    var address = ""
    var replies = Vault.load("replies") != nil
}

struct ThreadsView: View {
    @ObservedObject var studio: Studio
    @StateObject private var browser = ThreadBrowser()
    @State private var credential: Credential?
    @State private var replies = false
    @State private var permissions = false
    private var account: String { replies ? "replies" : "threads" }
    private var mode: String { replies ? "Voice Replies" : "Threads" }
    @State private var form = PairingForm()
    @State private var work: Task<Void, Never>?
    @State private var message: String?
    @State private var band = true
    @Environment(\.scenePhase) private var phase
    let entry: ThreadsEntry

    var body: some View {
        DetailSheet(title: "Mac threads") {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if browser.screen == nil {
                        Picker("Connection", selection: $replies) {
                            Text("Browse only").tag(false)
                            Text("Voice Replies").tag(true)
                        }.pickerStyle(.segmented).disabled(work != nil)
                        .onChange(of: replies) { _, _ in loadPairing() }
                    }
                    if let screen = browser.screen {
                        browsing(screen)
                    } else if let credential {
                        ready(credential)
                    } else {
                        pairing
                    }
                    if work != nil { ProgressView().tint(.sea) }
                    if let error = message ?? browser.failure { WarningLine(message: error) }
                }.padding(18)
            }
            .background(Color.ink.ignoresSafeArea())
        }
        .onAppear {
            replies = entry.replies
            loadPairing()
        }
        .onDisappear { clear() }
        .onChange(of: phase) { _, value in
            if value != .active { clear() }
            else { checkPermissions() }
        }
    }

    private func loadPairing() {
        clear()
        credential = Vault.load(account)
        form.address = entry.replies == replies ? entry.address : ""
        message = nil
        checkPermissions()
    }

    private func checkPermissions() {
        permissions = AVAudioApplication.shared.recordPermission == .granted &&
            SFSpeechRecognizer.authorizationStatus() == .authorized
    }

    private func clear() {
        work?.cancel()
        work = nil
        form.code = ""
        browser.stop()
    }

    private var pairing: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Connect " + mode, systemImage: "macbook").font(.title2.bold())
            Text("Open Start " + mode + ".command on your Mac. Scan its QR with iPhone Camera or enter the full address below. Demo and Live stay paired.")
                .foregroundStyle(Color.dim)
            TextField("Tailscale address and fingerprint", text: $form.address)
                .textInputAutocapitalization(.never).autocorrectionDisabled().textFieldStyle(.roundedBorder)
            if let fingerprint = form.fingerprint {
                Text("Check the ending on your Mac  ·  " + fingerprint).font(.footnote.monospaced())
            }
            SecureField("8-digit " + mode + " code", text: $form.code)
                .keyboardType(.numberPad).textFieldStyle(.roundedBorder)
            Button("Pair " + mode) { pair() }
                .buttonStyle(MainButton()).disabled(!form.ready || form.fingerprint == nil)
        }.disabled(work != nil).plate()
    }

    private func pair() {
        guard phase == .active, work == nil, let details = try? PairDetails(form.address, code: form.code),
              details.endpoint.pin != nil else { return }
        form.code = ""
        message = nil
        let replies = replies, account = account
        work = Task { @MainActor in
            defer { if !Task.isCancelled { work = nil } }
            do {
                let saved = try await MacBridge(details.endpoint).pairThreads(details.code, replies: replies)
                do {
                    try Task.checkCancellation()
                    try Vault.save(saved, as: account)
                    credential = saved
                } catch {
                    try? await MacBridge(saved.endpoint, token: saved.token).revokeThreads(replies: replies)
                    throw error
                }
            } catch {
                if !Task.isCancelled { message = "Pairing unconfirmed. Check the address and code. If needed type revoke, then pair in the selected Mac window." }
            }
        }
    }

    private func ready(_ saved: Credential) -> some View {
        let client = MacBridge(saved.endpoint, token: saved.token)
        return VStack(alignment: .leading, spacing: 16) {
            Label("Saved on your Mac", systemImage: "bubble.left.and.bubble.right").font(.title2.bold())
            Text("Browse recent threads from the folders chosen on your Mac. Titles and answers appear on your glasses only when you start browsing.")
                .foregroundStyle(Color.dim)
            if replies {
                Text("Select your glasses for Bluetooth audio. A pinch on an answer starts on-device dictation. Review a short reply, then swipe right to add it to Mac history. Codex can answer from the conversation only.")
                    .foregroundStyle(Color.dim)
                if !permissions {
                    Button("Enable dictation") {
                        Task { @MainActor in
                            let io = SystemSpeechIO()
                            if await io.requestMicrophone() { _ = await io.requestSpeech() }
                            checkPermissions()
                            if !permissions { message = "Allow Microphone and Speech Recognition for Codex Display in Settings." }
                        }
                    }.buttonStyle(MainButton(light: false))
                }
            }
            Toggle("Direct Neural Band controls", isOn: $band)
            Text("Experimental. Switch off to use the lens buttons. Keep this screen open and your iPhone unlocked.")
                .font(.footnote).foregroundStyle(Color.dim)
            if !studio.glasses.connected || !studio.lensEnabled {
                Text("Connect your glasses and enable “Show replies in the lens” in Settings.").foregroundStyle(.orange)
            }
            Button("Show threads on glasses") {
                message = nil
                browser.stop()
                work = Task { @MainActor in
                    defer { if !Task.isCancelled { work = nil } }
                    do {
                        let rows = try await client.threads()
                        guard !Task.isCancelled, phase == .active, studio.canBrowseThreads, studio.glasses.connected,
                              studio.lensEnabled else { return }
                        studio.clearLens()
                        let voice = replies ? ThreadVoice(speech: Speech(), open: client.threadDetail, send: client.sendReply) : nil
                        browser.start(rows, glasses: studio.glasses, band: band, check: client.checkThreads,
                                      voice: voice, read: client.threadAnswer)
                    } catch {
                        if !Task.isCancelled { message = "Threads unavailable. Check Tailscale and the selected Mac window. If restarted, disconnect this pairing and scan again." }
                    }
                }
            }.buttonStyle(MainButton())
                .disabled((replies && !permissions) || !studio.glasses.connected || !studio.lensEnabled || !studio.canBrowseThreads)
            Button("Disconnect " + mode, role: .destructive) {
                browser.stop()
                let replies = replies
                do {
                    try Vault.save(nil, as: account)
                    credential = nil
                    message = nil
                    work = Task { @MainActor in
                        defer { if !Task.isCancelled { work = nil } }
                        do { try await client.revokeThreads(replies: replies) }
                        catch { if !Task.isCancelled { message = "Removed on iPhone. Type revoke in the old Mac window if still running." } }
                    }
                } catch { message = "Unable to remove the Threads pairing." }
            }
        }.disabled(work != nil).plate()
    }

    private func browsing(_ screen: ThreadScreen) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(studio.glasses.bandActive ? "NEURAL BAND" : "LENS BUTTONS", systemImage: "eyeglasses")
                .smallLabel().foregroundStyle(Color.sea)
            Text(screen.title).font(.headline).foregroundStyle(Color.dim)
            if let subtitle = screen.subtitle { Text(subtitle).font(.footnote).foregroundStyle(Color.dim) }
            Text(verbatim: screen.body).font(.title3).frame(maxWidth: .infinity, alignment: .leading)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104))]) {
                ForEach(screen.actions, id: \.self) { action in
                    Button(action.rawValue) { browser.tap(action, on: screen.id) }
                        .buttonStyle(MainButton(light: action == screen.primary))
                }
            }.disabled(browser.drawing)
            if studio.glasses.bandActive {
                Text(screen.actions.contains(.send) ? "Swipe right to send. Swipe left to cancel." : "Swipe up or down to browse. Pinch to select. Swipe left to go back.").foregroundStyle(Color.dim)
            }
            Button("Stop browsing") { browser.stop() }.buttonStyle(MainButton(light: false))
        }.plate()
    }
}
