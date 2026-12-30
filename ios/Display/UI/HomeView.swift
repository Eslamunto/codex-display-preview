import SwiftUI

private struct TrialStatus: View {
    @ObservedObject var log: FieldLog
    let liveConnected: Bool

    var body: some View {
        if let seconds = log.secondsRemaining {
            Text("Field test · \(seconds) s left · \(log.route)")
                .font(.footnote.weight(.medium)).monospacedDigit()
                .foregroundStyle(Color.sea).padding(.bottom, 6)
                .accessibilityIdentifier("trialCountdown")
        } else if let reminder = log.timedResult?.reminder(liveConnected: liveConnected) {
            Text(reminder)
                .font(.footnote.weight(.medium)).foregroundStyle(liveConnected ? Color.orange : Color.sea)
                .padding(.bottom, 6).accessibilityIdentifier("trialFinished")
        }
    }
}

struct HomeView: View {
    @ObservedObject var studio: Studio
    @FocusState private var editing: Bool
    @State private var confirm: Studio.RequestReview?
    @State private var liveConsent = false
    @State private var expandedCaption = false
    @State private var showApproval: TaskDesk.PendingAction?
    #if DEBUG
        @State private var testingGlasses = ProcessInfo.processInfo.arguments.contains("--check-glasses")
    #endif
    var body: some View {
        VStack(spacing: 0) {
            header
            TrialStatus(log: studio.log, liveConnected: studio.live.isConnected)
            if studio.glasses.pairingInProgress, let code = studio.glasses.pairingCode {
                Text("Pairing code  " + code).font(.headline.monospaced()).padding()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    ViewfinderPanel(finder: studio.finder)
                    if let msg = studio.alert { WarningLine(message: msg).onTapGesture { studio.alert = nil } }
                    if studio.calling { livePanel }
                    if studio.glasses.lensWaiting { lensRetry }
                    taskSection
                    compose
                    if studio.live.isFinishing {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Call ended. Waiting for final usage…").font(.subheadline)
                            Spacer()
                        }.plate().accessibilityIdentifier("liveFinishing")
                    } else if !studio.calling {
                        if studio.live.finalUsageUnavailable {
                            Text("Final usage unavailable. Check your OpenAI usage for this call.")
                                .font(.footnote).foregroundStyle(Color.dim)
                                .accessibilityIdentifier("liveUsageUnavailable")
                        }
                        liveInvite
                    }
                }.padding(.horizontal, 18).padding(.top, 8).padding(.bottom, 40)
            }.scrollDismissesKeyboard(.interactively)
        }
        .background(Color.ink.ignoresSafeArea())
        .onTapGesture { editing = false }
        #if DEBUG
            .sheet(isPresented: $testingGlasses) {
                GlassesCheck(glasses: studio.glasses)
            }
        #endif
        .sheet(item: $studio.threadsEntry) { entry in ThreadsView(studio: studio, entry: entry) }
        .sheet(isPresented: $studio.settings) { SettingsView(studio: studio) }
        .sheet(item: $confirm) { review in ConfirmRequest(studio: studio, review: review) }
        .sheet(item: $showApproval) { review in ApprovalView(desk: studio.desk, review: review) }
        .sheet(isPresented: $studio.result) {
            DetailSheet(title: "Codex result") {
                ScrollView {
                    Text(ReplyText(studio.desk.current?.answer ?? studio.desk.current?.progress ?? "").formatted)
                        .lineSpacing(5).textSelection(.enabled).padding()
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .sheet(isPresented: Binding(get: { studio.onDeviceText != nil }, set: { if !$0 { studio.onDeviceText = nil } }))
        {
            DetailSheet(title: "On-device text") {
                VStack {
                    ScrollView {
                        Text(studio.onDeviceText ?? "").textSelection(.enabled).frame(
                            maxWidth: .infinity, alignment: .leading
                        ).padding()
                    }
                    Button("Use as question") {
                        studio.prompt = studio.onDeviceText ?? ""
                        studio.onDeviceText = nil
                    }
                    .buttonStyle(MainButton()).padding()
                }
            }
        }
        .alert("Start Live voice?", isPresented: $liveConsent) {
            Button("Start voice") { Task { await studio.startCall() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "Your microphone will send audio to OpenAI. Video stays off until you choose Share live. API usage is billed separately. This call stops after five minutes."
            )
        }
        .alert(
            "Set up Wi-Fi Aware",
            isPresented: Binding(
                get: { studio.finder.active && studio.glasses.pairingCode != nil && !studio.glasses.pairingInProgress },
                set: { _ in })
        ) {
            Button("Continue") { studio.glasses.confirmPairing() }
            Button("Cancel", role: .cancel) { studio.glasses.cancelPairing() }
        } message: {
            Text("Enter this code when prompted to pair your glasses.\n" + (studio.glasses.pairingCode ?? ""))
        }
        .onChange(of: studio.proposal) { _, new in
            if new && studio.desk.connected { confirm = studio.requestReview }
        }
        .onChange(of: studio.desk.review) { _, current in
            // Recovery can return the same proposal. Only a fresh tap opens it.
            if showApproval != current { showApproval = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            confirm = nil
            showApproval = nil
            liveConsent = false
            editing = false
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            DisplayMark().frame(width: 30, height: 30)
            Text("Codex Display").font(.system(.headline, design: .rounded, weight: .bold))
            Spacer(minLength: 0)
            Button {
                studio.settings = true
            } label: {
                HStack(spacing: 6) {
                    let desk = studio.desk
                    Circle().fill(desk.connected && !desk.waitingForMac ? Color.sea : Color.dim)
                        .frame(width: 6, height: 6)
                    Text(desk.waitingForMac ? "Checking…" : desk.connected ? "Mac" : desk.credential == nil ? "Pair Mac" : "Offline")
                        .font(.caption.weight(.medium))
                }.padding(.horizontal, 10).frame(height: 33).background(.white.opacity(0.07), in: Capsule())
            }.foregroundStyle(Color.white).accessibilityIdentifier("pairStatus")
            Button {
                if studio.canBrowseThreads { studio.threadsEntry = ThreadsEntry() }
                else { studio.alert = "Finish the current task, camera or audio session before browsing threads." }
            } label: {
                Image(systemName: "bubble.left.and.bubble.right")
            }.buttonStyle(IconButton()).accessibilityLabel("Mac threads").accessibilityIdentifier("macThreads")
            Button {
                studio.settings = true
            } label: {
                Image(systemName: "slider.horizontal.3")
            }.buttonStyle(IconButton())
                .accessibilityLabel("Settings").accessibilityIdentifier("settings")
        }.padding(.horizontal, 18).padding(.vertical, 10)
    }

    private var compose: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(studio.proposal ? "REVIEW LIVE REQUEST" : "ASK CODEX").smallLabel().foregroundStyle(Color.dim)
                Spacer()
                if let project = studio.desk.project {
                    Menu {
                        ForEach(studio.desk.projects) { item in
                            Button(item.name) {
                                studio.selectProject(item.id)
                            }
                        }
                    } label: {
                        Label(project.name, systemImage: "folder").font(.footnote.weight(.medium)).lineLimit(1)
                    }
                    .disabled(studio.desk.pending || studio.desk.projects.count < 2)
                }
            }
            TextField("Ask about a frame or your project…", text: $studio.prompt, axis: .vertical)
                .accessibilityIdentifier("prompt")
                .focused($editing).lineLimit(2...6).font(.body).textFieldStyle(.plain)
                .disabled(studio.speech.listening)
            if studio.prompt.utf16.count > 12000 { WarningLine(message: "Shorten the question to 12,000 characters.") }
            HStack(spacing: 10) {
                if !studio.calling {
                    Button {
                        Task { await studio.dictate() }
                    } label: {
                        Image(systemName: studio.speech.listening ? "stop.fill" : "mic")
                    }.buttonStyle(IconButton(active: studio.speech.listening)).disabled(studio.speech.requesting)
                        .accessibilityLabel(studio.speech.listening ? "Stop dictation" : "Dictate")
                }
                if studio.proposal {
                    let reviewed = studio.requestReview
                    Button("Decline") { studio.rejectProposal(reviewed) }.font(.subheadline)
                } else if studio.calling {
                    Button("Use speech") { studio.prompt = studio.question }.font(.footnote).disabled(
                        studio.question.isEmpty)
                } else {
                    Menu {
                        Button("Ask only") { studio.draft = false }
                        Button("Draft a file") { studio.draft = true }
                    } label: {
                        HStack(spacing: 6) {
                            Text(studio.draft ? "Draft file" : "Ask only")
                            Image(systemName: "chevron.down").font(.caption2)
                        }.font(.footnote.weight(.medium)).foregroundStyle(Color.dim)
                    }.accessibilityIdentifier("mode")
                }
                Spacer()
                Button {
                    editing = false
                    if studio.desk.connected { confirm = studio.requestReview } else { studio.settings = true }
                } label: {
                    HStack(spacing: 6) {
                        Text(studio.desk.connected ? "Review" : "Connect")
                        Image(systemName: "arrow.up.right").font(.caption)
                    }.padding(.horizontal, 15).frame(height: 42).font(.subheadline.weight(.semibold))
                        .background(Color.sea, in: Capsule()).foregroundStyle(Color.ink)
                }.accessibilityIdentifier("reviewRequest")
                    .disabled(!studio.canAsk && studio.desk.connected).opacity(
                        !studio.canAsk && studio.desk.connected ? 0.45 : 1)
            }
        }.plate()
    }
    private var liveInvite: some View {
        Button {
            if studio.liveAuth != nil { liveConsent = true } else { studio.settings = true }
        } label: {
            HStack(spacing: 13) {
                Image(systemName: "waveform").font(.title2).foregroundStyle(Color.sea).frame(width: 44, height: 44)
                    .background(Color.sea.opacity(0.1), in: Circle())
                VStack(alignment: .leading, spacing: 4) {
                    Text(studio.liveAuth != nil ? "Start live voice" : "Set up live voice").font(
                        .subheadline.weight(.semibold)
                    ).foregroundStyle(.white)
                    Text("Interrupt anytime and share video on demand.").font(.caption).foregroundStyle(Color.dim)
                        .multilineTextAlignment(.leading)
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(Color.dim).font(.footnote)
            }.padding(.horizontal, 4)
        }.accessibilityIdentifier("live")
    }
    private var lensRetry: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Lens waiting", systemImage: "eyeglasses").font(.headline)
            Text(studio.finder.sharing
                ? "Stop sharing video to retry the latest card. Voice stays on."
                : "Stop the glasses camera to retry the latest card.")
                .font(.subheadline)
            Button("Stop camera and show") {
                guard studio.glasses.lensWaiting, studio.finder.source == .glasses else { return }
                studio.finder.stop()
            }.buttonStyle(MainButton()).accessibilityIdentifier("retryLens")
            Button("Dismiss card") { studio.clearLens() }
        }.plate()
    }
    private var livePanel: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Label(studio.live.isMuted ? "Muted" : studio.liveState, systemImage: "waveform").font(
                    .subheadline.bold()
                ).foregroundStyle(Color.sea)
                Spacer()
                if studio.live.isConnected {
                    Button {
                        studio.live.setMuted(!studio.live.isMuted)
                    } label: {
                        Image(systemName: studio.live.isMuted ? "mic.slash.fill" : "mic.fill")
                    }
                    .buttonStyle(IconButton()).accessibilityLabel(studio.live.isMuted ? "Unmute" : "Mute")
                }
                Button {
                    studio.endCall()
                } label: {
                    Image(systemName: "phone.down.fill").frame(width: 48, height: 40).background(.red, in: Capsule())
                        .foregroundStyle(.white)
                }
                .accessibilityLabel("End call")
            }
            if !studio.question.isEmpty { Text(studio.question).foregroundStyle(Color.dim).lineLimit(3) }
            if !studio.reply.isEmpty {
                Text(studio.reply).lineLimit(expandedCaption ? nil : 5).textSelection(.enabled)
                Button(expandedCaption ? "Collapse caption" : "Expand caption") {
                    expandedCaption.toggle()
                }.font(.subheadline.weight(.medium))
            }
        }.plate().onDisappear { expandedCaption = false }
    }
    @ViewBuilder private var taskSection: some View {
        let desk = studio.desk
        if desk.pending && !desk.hasCurrentTaskStatus {
            VStack(alignment: .leading, spacing: 11) {
                HStack {
                    Text(desk.waitingForMac ? "CHECKING MAC…" : desk.connected ? "STATUS UNAVAILABLE" : "MAC OFFLINE")
                        .smallLabel().foregroundStyle(desk.waitingForMac ? Color.dim : Color.orange)
                    Spacer()
                    if desk.current != nil { cancelButton }
                }
                Text("Result unknown. The app won’t resend your request.")
                    .font(.subheadline).accessibilityIdentifier("pendingTaskStatus")
                checkMacButton
            }.plate()
        } else {
            if let current = desk.current { taskPanel(current) }
            if let issue = desk.problem {
                VStack(alignment: .leading, spacing: 10) {
                    WarningLine(message: issue)
                    checkMacButton
                }.plate()
            }
        }
    }

    private var checkMacButton: some View {
        Button("Check Mac status") { Task { await studio.desk.refresh() } }
            .disabled(studio.desk.checking || studio.desk.busy)
    }

    private var cancelButton: some View {
        let action = studio.desk.pendingAction
        return Button("Cancel", role: .destructive) {
            guard let action else { return }
            Task { await studio.desk.cancel(action) }
        }.disabled(action == nil)
    }

    private func taskPanel(_ current: Job) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                if current.status.pending && current.status != .review {
                    ProgressView().tint(.sea).accessibilityIdentifier("taskProgress")
                }
                Text(current.status == .review ? "APPROVAL NEEDED" : "CODEX").smallLabel().foregroundStyle(Color.sea)
                if let source = studio.desk.currentOrigin {
                    Text(source + " frame").font(.caption).foregroundStyle(Color.dim)
                        .accessibilityIdentifier("answerSource")
                }
                Spacer()
                if current.status.pending {
                    cancelButton
                } else {
                    Button {
                        studio.clearResult()
                    } label: {
                        Image(systemName: "xmark")
                    }.accessibilityLabel("Clear result")
                }
            }
            Text(current.progress).font(.subheadline.weight(.semibold))
            if let review = studio.desk.review {
                Button("Review file") {
                    if studio.desk.review == review { showApproval = review }
                }
                .buttonStyle(MainButton()).accessibilityIdentifier("reviewFile")
            } else if let answer = current.answer {
                Text(ReplyText(answer).formatted).font(.subheadline).lineLimit(5).textSelection(.enabled)
                HStack {
                    Button("Full answer") { studio.result = true }.accessibilityIdentifier("answer")
                    Spacer()
                    if !studio.calling {
                        Button(studio.speech.speaking ? "Stop" : "Read aloud") {
                            if studio.speech.speaking {
                                studio.speech.stop()
                            } else {
                                studio.speech.speak(ReplyText(answer).spoken, headphones: studio.replyNeedsHeadset)
                            }
                        }
                    }
                }.font(.subheadline.weight(.medium))
            }
        }.plate()
    }
}
