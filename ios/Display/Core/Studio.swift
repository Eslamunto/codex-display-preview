import Combine
import PhotosUI
import SwiftUI
import Vision

@MainActor
final class Studio: ObservableObject {
    #if DEBUG && targetEnvironment(simulator)
        let previewThreads = ThreadBrowser()
    #endif
    let glasses: GlassesController
    let finder: Viewfinder
    let speech: Speech
    let live: LiveController
    let desk: TaskDesk
    let log = FieldLog()
    @Published var prompt = ""
    @Published var draft = false
    @Published var alert: String?
    @Published var settings = false {
        didSet { if !settings { pairing.code = "" } }
    }
    @Published var pairing = PairingForm()
    @Published var threadsEntry: ThreadsEntry?
    var canBrowseThreads: Bool {
        !desk.pending && !calling && !finder.active && !speech.listening && !speech.requesting && !speech.speaking
    }
    @Published var result = false
    @Published var onDeviceText: String?
    @Published private(set) var proposal = false
    @Published var liveState = ""
    @Published var question = ""
    @Published var reply = ""
    @Published var reading = false
    @Published var liveAuth = Vault.load("live")
    private let legacyLiveProxy = UserDefaults.standard.bool(forKey: "liveProxy")
    var livePath: Bool { liveAuth?.usesLiveGateway(legacyProxy: legacyLiveProxy) == true }
    @Published private(set) var liveTokenChecked = false
    private struct LiveWarning {
        let message: String
        let usbSetup: Bool
        let service: String?
    }
    private var lastLiveWarning: LiveWarning?
    private var checkID = UUID()
    @Published private(set) var settingUpLive = false
    private var enrollment: Task<Void, Never>?
    @Published var spoken = UserDefaults.standard.bool(forKey: "speakReplies") {
        didSet {
            UserDefaults.standard.set(spoken, forKey: "speakReplies")
            if !spoken {
                replyDestination = nil
                if speech.speaking { speech.stop() }
            }
        }
    }
    @Published var useHeadset = UserDefaults.standard.bool(forKey: "headset") {
        didSet {
            UserDefaults.standard.set(useHeadset, forKey: "headset")
            guard useHeadset else { return }
            // Turning this off again cannot restore an earlier speaker request.
            if replyDestination?.isPrivate != true { replyDestination = nil }
            if speech.speaking && !speech.playingPrivately { speech.stop() }
        }
    }
    // An absent preference preserves reconnect for previously set up glasses.
    @Published var reconnectGlasses = !UserDefaults.standard.bool(forKey: "deferGlassesAtLaunch") {
        didSet { UserDefaults.standard.set(!reconnectGlasses, forKey: "deferGlassesAtLaunch") }
    }
    @Published var lensEnabled = UserDefaults.standard.bool(forKey: "lens") {
        didSet {
            UserDefaults.standard.set(lensEnabled, forKey: "lens")
            if !lensEnabled {
                allowTaskCards = false
                clearLens()
            }
        }
    }
    private var subscriptions = Set<AnyCancellable>()
    private var active = true
    private var firstLiveInput: FieldLog.LiveQuestion?
    private var taskStarted: Double?
    private var liveTask: String?
    private var card: Task<Void, Never>?
    // TaskDesk permits one pending task. Only a submission in this foreground
    // session can mirror its updates. Recovered tasks stay on the phone.
    private var allowTaskCards = false
    enum CardOwner { case task, recognition, status }
    private var cardOwner: CardOwner?
    @Published private var reviewID = UUID()
    // Local recognition belongs to the frame even if the Mac goes offline.
    private var selectionID = UUID()
    private var importVersion = UUID()
    private var foregroundID = UUID()
    private var firstRun = true
    private var now: Double { ProcessInfo.processInfo.systemUptime }
    var calling: Bool { live.isConnected || live.isConnecting }
    var headset: Bool { useHeadset || finder.source == .glasses }
    // A camera change must not move a delayed answer onto the phone speaker.
    // Recovered tasks have no audio consent in memory and default to private.
    private var submittedPrivately = true
    private var replyDestination: Speech.Destination?
    var replyNeedsHeadset: Bool { submittedPrivately || headset }
    var canReadReplyAutomatically: Bool {
        replyDestination != nil && spoken && !calling && !speech.listening && !speech.requesting && active
            && replyDestination == speech.destination
    }
    var canAsk: Bool {
        !desk.pending && !desk.checking && !speech.requesting && !speech.listening
            && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && prompt.utf16.count <= 12000
    }

    /// Bind the open sheet to one destination, attachment and Live proposal.
    /// User edits to the question and the action remain part of that review.
    struct RequestReview: Identifiable, Equatable {
        let id: UUID
        let project: Project?
        let fromLive: Bool
    }
    var requestReview: RequestReview {
        RequestReview(id: reviewID, project: desk.project, fromLive: proposal)
    }

    init(
        live injectedLive: LiveController? = nil, desk injectedDesk: TaskDesk? = nil,
        speech injectedSpeech: Speech? = nil, phone: (any PhoneVideoInput)? = nil
    ) {
        speech = injectedSpeech ?? Speech()
        live = injectedLive ?? LiveController()
        desk = injectedDesk ?? TaskDesk()
        let g = GlassesController()
        glasses = g
        finder = Viewfinder(glasses: g, phone: phone)
        log.glassesBattery = { [weak g] in g?.batterySample }
        log.liveState = { [weak live] in (live?.isConnected == true, live?.videoEnabled == true) }
        for change in [desk.objectWillChange, live.objectWillChange, speech.objectWillChange, glasses.objectWillChange]
        {
            change.sink { [weak self] in self?.objectWillChange.send() }.store(in: &subscriptions)
        }
        // Recognition belongs to a single selection, even if the same UIImage
        // is attached again. A later caption may already own the lens.
        finder.$snapshot.dropFirst().sink { [weak self] _ in
            guard let self else { return }
            self.selectionID = UUID()
            self.reviewID = UUID()
            self.reading = false
            self.onDeviceText = nil
            if self.cardOwner == .recognition { self.clearLens() }
        }.store(in: &subscriptions)
        finder.onFrame = { [weak self] buffer in
            guard let self, self.live.sendFrame(buffer) else { return }
            if self.log.running { self.log.record("Shared video frame") }
        }
        finder.onVideo = { [weak self] enabled in
            guard let self else { return }
            self.live.setVideoEnabled(enabled)
            if enabled && !self.live.videoEnabled {
                self.log.record("Camera interrupted")
                self.finder.stopSharing()
                self.finder.problem = "Video unavailable. You can keep talking."
            }
        }
        finder.onBreak = { [weak self] interruption in
            guard let self else { return }
            if case .camera = interruption {
                // Recheck the same private route required for switching. Its
                // loss may be visible before the route notification arrives.
                if self.live.isConnected {
                    if self.live.canSwitchToGlasses() {
                        self.live.setVideoEnabled(false)
                    } else if self.calling {
                        self.endCall()
                    }
                }
                return
            }
            self.log.record("Glasses disconnected")
            // Reconnecting does not grant a pending request permission to
            // play or display its answer on the next headset.
            self.allowTaskCards = false
            self.replyDestination = nil
            self.card?.cancel()
            self.cardOwner = nil
            self.speech.stop()
            if self.headset { self.endCall() }
        }
        finder.onEvent = { [weak self] in self?.log.record($0) }
        desk.onEvent = { [weak self] event in
            guard let self else { return }
            self.log.recordTaskEvent(event, source: self.desk.currentOrigin.flatMap(LensSource.init(rawValue:)),
                                     review: self.desk.current?.status == .review)
        }
        desk.$connected.removeDuplicates().dropFirst().sink { [weak self] online in
            guard let self, !online else { return }
            self.reviewID = UUID()
            // Replace only the task's progress card. A Live caption may now own
            // the lens, and a recovered task still needs its original consent.
            guard self.cardOwner == .task, self.desk.pendingID != nil else { return }
            self.showCard("Mac offline", "Task status unknown. Check your iPhone.", owner: .task)
        }.store(in: &subscriptions)
        desk.onProjectChange = { [weak self] in
            self?.reviewID = UUID()
            self?.silenceTaskOutput()
        }
        desk.onConnect = { [weak self] endpoint in
            // Different Macs can offer identical project IDs and names.
            self?.reviewID = UUID()
            if endpoint == nil { self?.silenceTaskOutput() }
            self?.monitor(endpoint)
        }
        desk.onJob = { [weak self] in self?.update($0) }
        desk.onStatusRestored = { [weak self] job in
            guard let self, self.cardOwner == .task else { return }
            self.update(job)
        }
        desk.onLostTask = { [weak self] in
            guard let self else { return }
            self.replyDestination = nil
            if self.cardOwner == .task { self.clearLens() }
            guard self.liveTask != nil else { return }
            self.liveTask = nil
            self.proposal = false
            self.live.sendResult("No verified task result. Ask the user to check the Mac. Do not request a retry.")
        }
        speech.onWords = { [weak self] in self?.prompt = $0 }
        speech.onRouteChange = { [weak self] _ in
            guard let self, self.replyDestination != nil else { return }
            // The destination includes disconnects and resets, even if the port
            // returned. A new request made after the event keeps its own consent.
            if self.replyDestination != self.speech.destination {
                self.replyDestination = nil
            }
        }
        speech.$listening.removeDuplicates().dropFirst().sink { [weak self] listening in
            guard let self else { return }
            self.log.record(listening ? "Dictation started" : "Dictation stopped")
            if listening {
                self.showCard("Listening", "Tap the microphone again to stop.")
            } else {
                self.showCard("Review", "Check the question on your phone.")
            }
        }.store(in: &subscriptions)
        speech.onError = { [weak self] message in
            self?.alert = message
            self?.showCard("Audio unavailable", "Check your iPhone.")
        }
        speech.onInterruption = { [weak self] in
            self?.log.record("Audio interrupted")
            self?.alert = "Audio paused. Check the output, then tap Dictate or Read aloud to try again."
            self?.showCard("Audio paused", "Check the audio output on your iPhone.")
        }
        live.beginMeasurements = { [weak self] in self?.log.beginLiveMeasurements() }
        live.onStatus = { [weak self] status in self?.liveState = status }
        live.onUserTranscript = { [weak self] words in
            guard let self else { return }
            // Each delta updates the caption. Measure from the first input
            // transcript since the previous reply, including any revisions.
            if self.firstLiveInput == nil { self.firstLiveInput = self.log.liveQuestion() }
            self.question = words
            self.showCard("Listening", words, delay: 200)
        }
        live.onReply = { [weak self] words in
            guard let self else { return }
            if let firstInput = self.firstLiveInput {
                self.firstLiveInput = nil
                self.log.recordLiveReply(to: firstInput)
            }
            self.reply = words
            self.showCard("Display", words, delay: 300)
        }
        live.onError = { [weak self] message in
            guard let self else { return }
            self.firstLiveInput = nil
            self.liveWarning(message)
            self.liveState = ""
            self.finder.stop()
            self.proposal = false
            self.liveTask = nil
            self.log.record("Call failed")
            self.log.record("Call ended")
            self.showCard("Call ended", "Check the iPhone")
        }
        live.onDelegation = { [weak self] words in
            guard let self else { return }
            guard !self.desk.pending && self.prompt.isEmpty else {
                self.live.sendResult("No task submitted. Finish the current task or draft on the phone first.")
                return
            }
            // Even an identical transcript or a reused provider ID in a later
            // call needs a new review and fresh permission to share the answer.
            self.reviewID = UUID()
            self.proposal = true
            self.prompt = words
            self.showCard("Review request", "Check your iPhone before sending.")
        }
    }

    func monitor(_ endpoint: Endpoint?) {
        log.monitor(address: endpoint?.origin, session: endpoint.map { NetworkGuard(endpoint: $0).session() })
    }
    func open(_ url: URL) async {
        if url.host?.lowercased() == "live-usb" {
            guard let request = LiveUSB(url) else { return }
            guard enrollment == nil else { request.finish(false); return }
            let work = Task { await self.enrollLive(request) }
            enrollment = work
            await work.value
            enrollment = nil
            return
        }
        let replies = url.host?.lowercased() == "replies"
        if replies || url.host?.lowercased() == "threads" {
            guard canBrowseThreads, !settings, let invite = PairInvite(url, threads: true, replies: replies) else {
                alert = "Finish the current activity and scan the Threads QR again."
                return
            }
            threadsEntry = ThreadsEntry(address: invite.address, replies: replies)
            return
        }
        guard url.host?.lowercased() == "pair" else {
            await glasses.handleURL(url)
            return
        }
        guard desk.credential == nil, !desk.checking, !desk.pending, !calling else {
            alert = "End any call and disconnect your current Mac before scanning another pairing code."
            return
        }
        // Even re-scanning the same address can accompany a new one-time code.
        pairing = PairingForm()
        guard let invitation = PairInvite(url) else {
            let message = "That QR is invalid. Scan the address shown by your Mac."
            if settings { pairing.warning = message } else { alert = message }
            return
        }
        pairing.address = invitation.address
        settings = true
    }

    func pairMac(revision: UUID) async throws {
        guard active, settings, revision == pairing.revision, !calling else {
            throw ServiceError("Pairing changed. Check the address and enter a fresh code.")
        }
        let details = try PairDetails(pairing.address, code: pairing.code)
        pairing.code = ""
        try await desk.pair(details)
        pairing.address = ""
    }
    func boot() async {
        guard firstRun else { return }
        firstRun = false
        if (reconnectGlasses && UserDefaults.standard.bool(forKey: "glassesSetUp"))
            || ProcessInfo.processInfo.arguments.contains("--mock-glasses")
        {
            glasses.configure()
        }
        #if targetEnvironment(simulator)
            await openSimulatorDemo()
        #endif
        monitor(desk.credential?.endpoint)
        await desk.refresh()
    }
    func showCard(_ title: String, _ content: String, delay: Int = 0, owner: CardOwner = .status) {
        guard owner != .task || allowTaskCards else { return }
        card?.cancel()
        guard lensEnabled && glasses.connected && active else { return }
        // Supersede a pending retry immediately, before the caption delay.
        glasses.cancelPendingLens()
        cardOwner = owner
        card = Task { [weak self] in
            if delay > 0 { do { try await Task.sleep(for: .milliseconds(delay)) } catch { return } }
            guard let self, self.active, self.lensEnabled, !Task.isCancelled else { return }
            await self.glasses.show(title: title, text: content)
        }
    }
    func clearLens() {
        // A delayed caption can still be waiting before DAT sees it.
        card?.cancel()
        card = nil
        cardOwner = nil
        glasses.clearDisplay()
    }
    private func silenceTaskOutput() {
        replyDestination = nil
        allowTaskCards = false
        if speech.speaking { speech.stop() }
        if cardOwner == .task { clearLens() }
        result = false
    }
    func clearResult() {
        guard !desk.pending else { return }
        silenceTaskOutput()
        desk.clear()
    }
    func selectProject(_ id: String) {
        desk.selectProject(id)
    }
    func selectCamera(_ source: LensSource) {
        guard source != finder.source else { return }
        if calling && source == .glasses && !live.canSwitchToGlasses() {
            if finder.active || finder.sharing { finder.stop() }
            live.setVideoEnabled(false)
            // A lost private route already ended the call and reported why.
            if calling {
                finder.problem =
                    live.isConnecting
                    ? "Video is off. Wait for voice to connect, then try Glasses again."
                    : "Video is off. Connect your glasses or headphones for private audio, then tap Glasses again."
            }
            return
        }
        speech.stop()
        finder.select(source)
        if source == .glasses { glasses.configure() }
    }
    func dictate() async {
        guard !calling else { return }
        if speech.listening || speech.requesting {
            speech.stop()
        } else {
            await speech.dictate(headphones: headset)
        }
    }
    func submit(_ review: RequestReview, shareWithLive: Bool = false) async {
        guard canAsk, active, desk.connected, desk.project != nil else { return }
        guard review == requestReview else {
            alert = "The request changed. Review it again before sending."
            return
        }
        let submittedIn = foregroundID
        let text = prompt
        let origin = finder.origin
        let hasPhoto = finder.snapshot != nil
        let data = finder.snapshot.flatMap(Viewfinder.encode)
        guard !hasPhoto || data != nil else {
            alert = "Couldn’t prepare that frame. Try capturing it again."
            return
        }
        if proposal {
            if shareWithLive { liveTask = "sending" } else { keepLocal() }
        }
        let wasDraft = draft
        let destination = speech.destination
        submittedPrivately = headset || destination.isPrivate
        let permitted = destination.isPrivate || (destination.isPhone && !headset)
        replyDestination = spoken && !calling && permitted ? destination : nil
        prompt = ""
        draft = false
        finder.remove()
        speech.stop()
        taskStarted = now
        allowTaskCards = lensEnabled && glasses.connected
        showCard("Thinking", "Working on your Mac", owner: .task)
        await desk.submit(text: text, image: data, draft: wasDraft, origin: origin)
        if desk.current == nil && desk.problem != nil && active && submittedIn == foregroundID {
            if prompt.isEmpty {
                prompt = text
                draft = wasDraft
            }
            rejectProposal(clear: false)
        }
    }
    private func keepLocal() {
        live.sendResult("The phone is handling the task privately. Its result will stay on the phone.")
        proposal = false
        liveTask = nil
    }
    @discardableResult
    func rejectProposal(_ review: RequestReview) -> Bool {
        guard review.fromLive, review == requestReview else { return false }
        rejectProposal(clear: true)
        return true
    }
    private func rejectProposal(clear: Bool) {
        if proposal { live.sendResult("Request declined on the phone.") }
        proposal = false
        liveTask = nil
        if clear { prompt = "" }
    }
    private func update(_ job: Job) {
        if liveTask == "sending" {
            liveTask = job.id
            proposal = false
        }
        switch job.status {
        case .running, .queued: showCard("Thinking", job.progress, owner: .task)
        case .review: showCard("Review", "Approve or decline this file on your phone.", owner: .task)
        case .completed:
            defer { replyDestination = nil }
            guard let message = job.answer else { return }
            let spokenReply = ReplyText(message).spoken
            showCard(desk.currentOrigin.map { "Codex · " + $0 } ?? "Codex", spokenReply, owner: .task)
            if liveTask == job.id {
                live.sendResult(String(message.prefix(1200)))
                liveTask = nil
            } else if let replyDestination, canReadReplyAutomatically, !replyNeedsHeadset || replyDestination.isPrivate
            {
                speech.speak(spokenReply, headphones: replyNeedsHeadset, destination: replyDestination) {
                    [weak log, taskStarted] began in
                    guard let taskStarted else { return }
                    log?.recordTaskEvent("Time to spoken reply · \(Int((began - taskStarted) * 1000)) ms")
                }
            }
        case .failed, .cancelled:
            replyDestination = nil
            showCard(job.status == .cancelled ? "Cancelled" : "Task failed", job.progress, owner: .task)
            if liveTask == job.id {
                live.sendResult(job.progress)
                liveTask = nil
            }
        }
    }
    private func liveWarning(_ message: String?, usbSetup: Bool = false) {
        let visible = lastLiveWarning.flatMap { $0.message == alert ? $0 : nil }
        guard let message else {
            if visible != nil { alert = nil }
            lastLiveWarning = nil
            return
        }
        // A USB retry may temporarily cover an unresolved service warning.
        // Keep only that one message and never revive a dismissed alert.
        let failures: [LiveError] = [.provider, .providerLimit, .providerUnreachable, .counterUnavailable, .rateLimit]
        let serviceFailure = failures.contains { $0.localizedDescription == message }
        let checking = usbSetup || message == LiveError.authorization.localizedDescription
        let covered = checking ? visible?.service : nil
        lastLiveWarning = LiveWarning(message: message, usbSetup: usbSetup && !serviceFailure,
                                      service: serviceFailure ? message : covered)
        alert = message
    }
    private func resetLiveCheck() {
        checkID = UUID()
        liveTokenChecked = false
    }
    func connectLive(address: String, token: String, throughMac: Bool) throws {
        let endpoint: Endpoint
        if throughMac {
            guard let mac = desk.credential?.endpoint else { throw ServiceError("Pair the Mac first.") }
            endpoint = mac
        } else {
            endpoint = try Endpoint(address)
        }
        let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let item = Credential(endpoint: endpoint, token: value, liveViaMac: throughMac)
        let broker = try item.liveBroker(pairedWith: desk.credential, legacyProxy: legacyLiveProxy)
        _ = try LiveOffer(broker: broker, token: value)
        try Vault.save(item, as: "live")
        resetLiveCheck()
        liveAuth = item
    }
    func forgetLive() throws {
        endCall()
        try Vault.save(nil, as: "live")
        liveAuth = nil
        resetLiveCheck()
        liveWarning(nil)
    }
    private func enrollLive(_ request: LiveUSB) async {
        var saved = false
        defer { request.finish(saved) }
        guard !settingUpLive, !calling, !desk.pending, let mac = desk.credential,
            request.matches(mac.endpoint), liveAuth == nil || (livePath && liveAuth?.endpoint == mac.endpoint)
        else {
            liveWarning("Finish any task or call and pair this Mac over Tailscale before setting up Live.", usbSetup: true)
            return
        }
        resetLiveCheck()
        settingUpLive = true
        let previous = liveAuth
        defer { settingUpLive = false }
        do {
            let token = try await request.receive()
            guard active, !Task.isCancelled, desk.credential == mac else { throw CancellationError() }
            _ = try await MacBridge(mac.endpoint, token: mac.token).projects()
            guard active, !Task.isCancelled, desk.credential == mac else { throw CancellationError() }
            let new = Credential(endpoint: mac.endpoint, token: token, liveViaMac: true)
            try await verifyLive(new)
            guard active, !Task.isCancelled, desk.credential == mac, liveAuth == previous, !calling else {
                throw CancellationError()
            }
            try connectLive(address: "", token: token, throughMac: true)
            guard Vault.load("live") == new else { throw LiveError.configuration }
            saved = true
            liveTokenAccepted(viaUSB: true)
            settings = true
        } catch let error as LiveError {
            liveWarning(error.localizedDescription, usbSetup: true)
        } catch {
            liveWarning("USB setup stopped. Keep the phone unlocked and check your private Mac connection.", usbSetup: true)
        }
    }
    func checkLiveAuthorization() async throws {
        guard !calling, !settingUpLive else { throw LiveError.busy }
        resetLiveCheck()
        let attempt = checkID
        guard let credentials = liveAuth else { throw LiveError.configuration }
        try await verifyLive(credentials)
        guard checkID == attempt, credentials == liveAuth else { return }
        liveTokenAccepted(viaUSB: false)
    }
    func liveTokenAccepted(viaUSB: Bool) {
        liveTokenChecked = true
        // A successful token check makes no provider request and reserves no start.
        guard let warning = lastLiveWarning else { return }
        if warning.message == LiveError.authorization.localizedDescription || (viaUSB && warning.usbSetup) {
            liveWarning(alert == warning.message ? warning.service : nil)
        }
    }
    private func verifyLive(_ credentials: Credential) async throws {
        let url = try credentials.liveBroker(pairedWith: desk.credential, legacyProxy: legacyLiveProxy)
        let session = NetworkGuard(endpoint: credentials.endpoint).session()
        defer { session.invalidateAndCancel() }
        do {
            try await LiveOffer(broker: url, token: credentials.token).checkAuthorization(
                session: session, allowLegacyMac: credentials.endpoint.pin != nil)
        } catch is URLError {
            throw LiveError.network
        }
    }
    func startCall() async {
        guard active, !calling, !live.isFinishing, !settingUpLive else { return }
        resetLiveCheck()
        guard let credentials = liveAuth else {
            settings = true
            return
        }
        let url: URL
        do {
            url = try credentials.liveBroker(pairedWith: desk.credential, legacyProxy: legacyLiveProxy)
        } catch {
            liveWarning(error.localizedDescription)
            return
        }
        speech.stop()
        firstLiveInput = nil
        question = ""
        reply = ""
        let session = NetworkGuard(endpoint: credentials.endpoint).session()
        defer { session.finishTasksAndInvalidate() }
        do {
            try await live.start(broker: url, token: credentials.token, requireHeadset: headset, session: session)
            if active && live.isConnected {
                liveWarning(nil)
                log.record("Call started")
                showCard("Listening", "Video is off")
            } else {
                endCall()
            }
        } catch is CancellationError {} catch {
            log.record("Call failed")
            liveState = ""
            liveWarning(error.localizedDescription)
        }
    }
    func endCall() {
        if calling { log.record("Call ended") }
        finder.cancelPendingAction()
        // Disable outgoing media first. Closing the preview then cannot send
        // a redundant camera update over a channel that is already closing.
        live.stop()
        if finder.sharing { finder.stop() }
        liveTask = nil
        proposal = false
        firstLiveInput = nil
        clearLens()
    }
    func goPrivate() {
        active = false
        threadsEntry = nil
        pairing.code = ""
        foregroundID = UUID()
        resetLiveCheck()
        enrollment?.cancel()
        replyDestination = nil
        allowTaskCards = false
        cardOwner = nil
        importVersion = UUID()
        desk.pause()
        log.record("App backgrounded")
        speech.stop()
        endCall()
        finder.stop()
        glasses.stopAll()
        draft = false
        result = false
        prompt = ""
        onDeviceText = nil
        question = ""
        reply = ""
    }
    func resume() async {
        active = true
        await desk.resume()
    }

    func choosePhoto(_ item: PhotosPickerItem) async {
        guard active else { return }
        finder.stop()
        let capture = finder.generation
        importVersion = UUID()
        let key = importVersion
        do {
            guard let data = try await item.loadTransferable(type: Data.self),
                let source = CGImageSourceCreateWithData(data as CFData, nil),
                let image = CGImageSourceCreateThumbnailAtIndex(
                    source, 0,
                    [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 1536,
                    ] as CFDictionary)
            else { throw ServiceError("Choose a still photo.") }
            if active && importVersion == key && finder.generation == capture { finder.attach(UIImage(cgImage: image)) }
        } catch {
            if active && importVersion == key && finder.generation == capture {
                alert = "Couldn’t load this photo. Choose another image."
            }
        }
    }

    func readText() async {
        guard let snapshot = finder.snapshot, let image = Viewfinder.encode(snapshot), !reading else { return }
        let selection = selectionID
        reading = true
        let words = await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.automaticallyDetectsLanguage = true
            do {
                try VNImageRequestHandler(data: image).perform([request])
                return request.results?.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
            } catch { return nil }
        }.value
        guard selection == selectionID, active else { return }
        reading = false
        guard let words, !words.isEmpty else {
            alert = "No text found. Move closer or use a brighter image."
            return
        }
        onDeviceText = words
        showCard("On this device", words, owner: .recognition)
    }
}
