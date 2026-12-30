import AVFAudio
import Network
import SwiftUI

/// Opt-in observations for physical field trials. No raw logs, identifiers or media.
@MainActor
final class FieldLog: ObservableObject {
    enum Mode: String, CaseIterable {
        case snapshot = "Snapshots"
        case voice = "Voice + stills"
        case video = "Live video"
    }
    enum Transport: String, CaseIterable {
        case bluetooth = "Bluetooth Classic"
        case standard = "Standard Wi-Fi"
        case reconnect = "Capture then reconnect"
        case aware = "Wi-Fi Aware"
        static var build: Transport {
            if Bundle.main.object(forInfoDictionaryKey: "WiFiAwareServices") != nil { return .aware }
            if Bundle.main.object(forInfoDictionaryKey: "UISupportedExternalAccessoryProtocols") != nil {
                return .bluetooth
            }
            return .standard
        }
    }
    enum Observation: String, CaseIterable {
        case untested = "Not assessed"
        case clear = "Clear"
        case unclear = "Hard to read"
        case fallback = "Needed iPhone"
        case interrupted = "Interrupted"
        case failed = "Failed"
    }
    struct Entry: Identifiable {
        let id: Int
        let seconds: Double
        let label: String
        var line: String { String(format: "+%.2fs  %@", seconds, label) }
    }

    @Published var mode: Mode = .snapshot
    @Published var transport: Transport = .build
    @Published var macAsleep = false
    @Published var observation: Observation = .untested
    @Published var weakSignal = false
    @Published var probes = false
    @Published var twoMinuteTrial = false
    @Published var firmware = ""
    @Published private(set) var running = false
    @Published private(set) var entries = [Entry]()
    @Published private var reports = [Report]()
    var history: [String] { rows.map(\.text) }
    @Published private(set) var elapsed = 0
    @Published private(set) var route = "Waiting"
    var bytes: Int { totals.bytes }
    var mediaLine: String { totals.mediaLine }
    @Published private(set) var macAvailable = false

    private var startTime = 0.0
    nonisolated private static let target = 120
    private var timed = false
    var secondsRemaining: Int? {
        running && timed ? max(0, Self.target - elapsed) : nil
    }
    struct TimedResult {
        let id: Int
        let seconds: Int
        let outcome: Observation

        func reminder(liveConnected: Bool) -> String? {
            if liveConnected { return "Live active · End the call to stop charges" }
            return outcome == .untested ? "Measurement ended · Rate in Field tests" : nil
        }
    }
    var timedResult: TimedResult? {
        guard !running, let latest = reports.first, latest.timed else { return nil }
        return TimedResult(id: latest.id, seconds: latest.seconds, outcome: latest.outcome)
    }
    func rate(_ outcome: Observation, trial: Int) {
        guard timedResult?.id == trial else { return }
        reports[0].outcome = outcome
    }
    private var phoneBattery: TrialBattery?
    struct GlassesBattery {
        let connection: UUID
        let percent: Int
    }
    var glassesBattery: () -> GlassesBattery? = { nil }
    private var startingGlassesBattery: GlassesBattery?

    private var glassesChange: String {
        guard let start = startingGlassesBattery, let end = glassesBattery(),
            start.connection == end.connection, (0...100).contains(start.percent),
            (0...100).contains(end.percent) else { return "Unavailable" }
        return "\(start.percent)% → \(end.percent)%"
    }
    private var restoreBatteryMonitoring = false
    private var macURL: URL?
    private var macSession: URLSession?
    private let internetSession: () -> URLSession
    private let makePathMonitor: () -> NWPathMonitor?
    private let notifications: NotificationCenter
    private var pathObserver: NWPathMonitor?
    private var audioObserver: NSObjectProtocol?
    private var trialSequence = 0
    private var timer: Task<Void, Never>?
    // One pair per phase and network, bounded even during rapid path changes.
    private var cameraPhase = "Before capture"
    private var phaseRevision = 0
    private var routeRevision = 0
    private var openedHere = false
    var liveState: () -> (connected: Bool, video: Bool) = { (false, false) }
    private var submittedHere = false
    private var probeGeneration = 0
    private var checks: [Int: (label: String, task: Task<Void, Never>)] = [:]
    private var videoStart: Double?
    private var sentFrameInCurrentShare = false
    private var videoSeconds = 0.0
    private var totals = Totals()
    private var setup: TrialSummary.Setup?
    private var sequence = 0
    private let clock: () -> Double
    private var uptime: Double { clock() }
    var phonePower: () -> UIDevice.BatteryState = { UIDevice.current.batteryState }
    var phoneLevel: () -> Float = { UIDevice.current.batteryLevel }

    private static let allowed: Set<String> = [
        "Opening iPhone", "Opening Glasses", "Closed iPhone", "Closed Glasses",
        "Live video started", "Live video stopped", "Still requested", "Frame selected · iPhone",
        "Frame selected · Glasses", "Call started", "Call ended", "Task submitted",
        "Task failed", "Task cancelled", "Audio interrupted", "Dictation started",
        "Dictation stopped", "Glasses disconnected", "App backgrounded",
        "Mac online", "Mac unavailable", "Call failed", "Camera interrupted", "Shared video frame",
        "Stale preview · video rejected", "Stale preview · still rejected",
    ]
    private static let timings: Set<String> = [
        "iPhone first frame", "Glasses first frame", "Time to live reply",
        "Time to task result", "Time to spoken reply",
    ]

    // Render the summary from the original trial's counters so late samples
    // never change the next trial or bring back a cleared report.
    private final class Totals {
        var facts = TrialSummary()
        var imageBytes = 0
        var rtpBytes: Int?
        var unsampled = 0
        var bytes: Int { imageBytes + (rtpBytes ?? 0) }

        var mediaLine: String {
            let images = imageBytes == 0 ? "none" : "\(imageBytes) B"
            let traffic: String
            if let rtpBytes {
                traffic = "\(rtpBytes) B" + (unsampled > 0 || partial ? " (partial)" : "")
            } else {
                traffic = unsampled > 0 ? "unavailable" : "not used"
            }
            return "Prepared images \(images) · RTP \(traffic)"
        }

        var seconds: Double?
        var pending = 0
        var missing = false
        var activeCalls = 0
        var partial = false

        func usage(videoSeconds: Double) -> String {
            var result = "No confirmed Live usage"
            if let seconds {
                result = String(format: "Live usage %.2f s", seconds)
                // The video timer covers the entire trial. A missing receipt
                // could otherwise assign one call's video to another call.
                if !partial && pending == 0 && !missing {
                    let charge = (seconds * 0.05 + min(seconds, videoSeconds) * 0.02) / 60
                    result += String(format: " · est. $%.4f before backend costs", charge)
                } else {
                    result += " confirmed · total cost unknown"
                }
            }
            if partial { result += " · trial ended during call" }
            else if pending > 0 { result += " · final usage pending" }
            if missing { result += " · final usage unavailable" }
            return result
        }
    }

    struct Row {
        let title: String
        let details: String
        let text: String
    }

    private struct Report {
        let id: Int
        let timed: Bool
        let setup: TrialSummary.Setup
        let seconds: Int
        var outcome: Observation
        let hardware: String
        let battery: String
        let videoSeconds: Double
        let totals: Totals
        let timeline: [String]

        var facts: TrialSummary { totals.facts }

        var exclusion: String? {
            if timed && seconds != FieldLog.target { return "Outside 120 s target" }
            let complete = !totals.partial && totals.pending == 0 && !totals.missing
                && totals.seconds != nil && totals.unsampled == 0 && totals.rtpBytes != nil
            return facts.exclusion(setup: setup, seconds: seconds, outcome: outcome,
                                   completeLive: complete, imageBytes: totals.imageBytes, videoSeconds: videoSeconds)
        }

        var match: TrialSummary.Match? {
            guard exclusion == nil, let camera = facts.cameras.first, let network = facts.networks.first else {
                return nil
            }
            return .init(setup: setup, seconds: seconds, camera: camera, network: network)
        }

        var row: Row {
            let title = "\(setup.mode.rawValue) · \(seconds) s · \(outcome.rawValue)"
            let details = [
                facts.route + " · " + (exclusion ?? "Eligible for comparison"),
                TrialSummary.Times.describe([facts.times], counts: false),
                "Battery \(battery) · video \(Int(videoSeconds)) s",
                totals.mediaLine, totals.usage(videoSeconds: videoSeconds),
            ].filter { !$0.isEmpty }.joined(separator: "\n")
            let text = ([title, hardware, setup.description, details] + timeline).joined(separator: "\n")
            return Row(title: title, details: details, text: text)
        }
    }

    var rows: [Row] { reports.map(\.row) }

    var comparison: String {
        guard !reports.isEmpty else { return "" }
        let eligible = reports.compactMap(\.match)
        let failed = reports.filter { $0.facts.failed($0.outcome) }.count
        var lines = ["Eligible \(eligible.count) of \(reports.count) · Failed or interrupted \(failed)"]
        var seen = Set<TrialSummary.Match>()
        for match in eligible where seen.insert(match).inserted {
            let values = reports.filter { $0.match == match }.map { $0.facts.times }
            guard values.count >= 2 else { continue }
            lines.append("Matched runs · \(values.count) · \(match.title)")
            lines.append(match.setup.description + " · firmware \(match.setup.firmware)")
            lines.append("Medians · " + TrialSummary.Times.describe(values))
        }
        return lines.joined(separator: "\n")
    }

    func beginLiveMeasurements() -> LiveController.Measurements? {
        guard running else { return nil }
        totals.facts.beginWork()
        totals.facts.calls += 1
        totals.pending += 1
        totals.activeCalls += 1
        totals.unsampled += 1
        var sampled = false
        var finished = false
        var stopped = false
        let stopMedia = { [weak totals] in
            guard !stopped else { return }
            stopped = true
            totals?.activeCalls -= 1
        }
        return LiveController.Measurements(
            traffic: { [weak self, weak totals] count in
                guard let self, let totals, !totals.partial, count >= 0, count <= Int.max - totals.bytes else { return }
                self.objectWillChange.send()
                if !sampled {
                    totals.unsampled -= 1
                    sampled = true
                }
                totals.rtpBytes = (totals.rtpBytes ?? 0) + count
            },
            mediaStopped: stopMedia,
            finish: { [weak self, weak totals] seconds in
                guard let self, let totals, !totals.partial, !finished else { return }
                self.objectWillChange.send()
                finished = true
                stopMedia()
                totals.pending -= 1
                if let seconds, seconds.isFinite, seconds >= 0, seconds < 1e10 {
                    totals.seconds = (totals.seconds ?? 0) + seconds
                    if self.running && self.totals === totals {
                        self.append(String(format: "Live usage · %.2f s", seconds))
                    }
                } else {
                    totals.missing = true
                }
            })
    }

    // Only one task can be pending. Recovered results and decisions may
    // arrive long after the report for the original submission was closed.
    func recordTaskEvent(_ event: String, source: LensSource? = nil, review: Bool = false) {
        if event == "Task submitted" {
            submittedHere = running
            if running {
                totals.facts.submission = source
                totals.facts.submittedDuringCall = totals.activeCalls > 0
            }
        }
        if review && submittedHere && running { totals.facts.draft = true }
        guard submittedHere || event == "Mac online" || event == "Mac unavailable" else { return }
        record(event)
    }

    struct LiveQuestion {
        fileprivate let trial: Int
        fileprivate let time: Double
        fileprivate let hadVideo: Bool
    }

    func liveQuestion() -> LiveQuestion {
        LiveQuestion(trial: trialSequence, time: uptime, hadVideo: sentFrameInCurrentShare)
    }

    func recordLiveReply(to question: LiveQuestion) {
        guard running, question.trial == trialSequence else { return }
        let ms = (uptime - question.time) * 1000
        guard ms.isFinite, ms >= 0, ms < 1e10 else { return }
        let line = "Time to live reply · \(Int(ms)) ms"
        // A voice-only question belongs in the timeline even if video starts
        // before the answer arrives. The first transcript owns that decision.
        if setup?.mode == .video, !question.hadVideo {
            append(line)
        } else {
            record(line)
        }
    }

    /// Only accept known events or unit-checked numeric measurements. Reconstruct
    /// every label so arbitrary request text can never pass through to a report.
    func record(_ event: String) {
        guard event.utf8.count < 80 else { return }
        if Self.allowed.contains(event) {
            if event == "Shared video frame" {
                guard running, videoStart != nil, totals.activeCalls > 0, !sentFrameInCurrentShare else { return }
                sentFrameInCurrentShare = true
                totals.facts.sharedFrame = true
            }
            if running {
                totals.facts.record(event, live: totals.activeCalls > 0)
                append(event)
            }
            switch event {
            case "Live video started":
                if running && videoStart == nil { videoStart = uptime }
            case "Live video stopped", "Call ended": if running { finishVideo() }
            case "Opening iPhone", "Opening Glasses":
                openedHere = running
                probeCamera(event)
            case "Closed Glasses", "Closed iPhone":
                openedHere = false
                probeCamera(event == "Closed Glasses" ? "After Glasses" : "After iPhone")
            default: break
            }
            return
        }
        let fields = event.components(separatedBy: " · ")
        guard fields.count == 2 else { return }
        let parts = fields[1].components(separatedBy: " ")
        guard parts.count == 2, let n = Double(parts[0]), n.isFinite, n >= 0, n < 1e10 else { return }
        switch (fields[0], parts[1]) {
        case ("Media payload", "B"):
            guard running, Int(n) <= Int.max - totals.bytes else { return }
            objectWillChange.send()
            totals.imageBytes += Int(n)
        case (let metric, "ms") where Self.timings.contains(metric):
            let frame = metric == "Glasses first frame" || metric == "iPhone first frame"
            if running && (!frame || openedHere) {
                totals.facts.timing(metric, Int(n))
                append("\(metric) · \(Int(n)) ms")
            }
            if metric == "Glasses first frame" { probeCamera("During Glasses") }
            if metric == "iPhone first frame" { probeCamera("During iPhone") }
        default: break
        }
    }

    func monitor(address: URL?, session: URLSession?) {
        let health = address?.appendingPathComponent("health")
        guard macSession !== session || macURL != health else { return }
        cancelProbes()
        if running {
            totals.facts.macChanged = true
            append("Mac pairing changed")
        }
        if macSession !== session { macSession?.invalidateAndCancel() }
        macURL = health
        macSession = session
        macAvailable = session != nil && address != nil
        if running { probe() }
    }

    func start() {
        guard !running else { return }
        timed = twoMinuteTrial
        entries.removeAll()
        setup = .init(mode: mode, transport: transport, macAsleep: macAsleep, weakSignal: weakSignal,
                      probes: probes, firmware: safeVersion)
        elapsed = 0
        totals = Totals()
        submittedHere = false
        openedHere = false
        videoSeconds = 0
        observation = .untested
        sequence = 0
        startTime = uptime
        running = true
        restoreBatteryMonitoring = UIDevice.current.isBatteryMonitoringEnabled
        UIDevice.current.isBatteryMonitoringEnabled = true
        phoneBattery = TrialBattery(notifications: notifications, power: phonePower, level: phoneLevel)
        startingGlassesBattery = glassesBattery()
        append("Trial started")
        if timed { append("Measurement target · 120 s") }
        audioRoute()
        trialSequence += 1
        audioObserver = notifications.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self, trialSequence] note in
            let lost = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
            MainActor.assumeIsolated {
                guard let self, self.running, self.trialSequence == trialSequence else { return }
                if lost {
                    self.totals.facts.record("Audio device removed")
                    self.append("Audio device removed")
                }
                self.audioRoute()
            }
        }
        // Retain only the current phase outside a trial. No earlier frame,
        // elapsed time, event or network probe is added to the new report.
        switch cameraPhase {
        case "Opening Glasses", "During Glasses":
            totals.facts.partial = true
            totals.facts.cameras.insert(.glasses)
            append("Trial started during Glasses capture")
        case "Opening iPhone", "During iPhone":
            totals.facts.partial = true
            totals.facts.cameras.insert(.phone)
            append("Trial started during iPhone capture")
        default: cameraPhase = "Before capture"
        }
        let live = liveState()
        if live.connected {
            totals.facts.partial = true
            append("Trial started during call")
            totals.unsampled += 1
            totals.missing = true
            if live.video { videoStart = startTime }
        }
        route = "Waiting"
        let path = makePathMonitor()
        pathObserver = path
        path?.pathUpdateHandler = { [weak self, weak path] info in
            let label: Network
            if info.status != .satisfied {
                label = .offline
            } else if info.usesInterfaceType(.cellular) {
                label = .cellular
            } else if info.usesInterfaceType(.wifi) {
                label = .wifi
            } else {
                label = .other
            }
            Task { @MainActor in
                guard let self, let path, self.pathObserver === path else { return }
                self.observeNetwork(label)
            }
        }
        path?.start(queue: DispatchQueue(label: "app.codexdisplay.reachability"))
        timer = Task { [weak self] in
            var delay = 1.0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard !Task.isCancelled, let self, self.running else { return }
                self.tick()
                // Aim for the next elapsed second so scheduling delays do not accumulate.
                delay = max(0.01, Double(self.elapsed + 1) - (self.uptime - self.startTime))
            }
        }
    }

    func tick() {
        guard running else { return }
        let previous = elapsed
        elapsed = Int(uptime - startTime)
        if elapsed >= (timed ? Self.target : 1_200) {
            stop()
            return
        }
        // Sample the current path once on a late wake. A missed interval
        // cannot be reconstructed by sending a burst of requests.
        if elapsed / 20 > previous / 20 { probe() }
    }

    enum Network: String {
        case wifi = "Wi-Fi", cellular = "Cellular", other = "Other", offline = "Offline"
    }

    func observeNetwork(_ network: Network) {
        guard running, route != network.rawValue else { return }
        totals.facts.networks.insert(network)
        route = network.rawValue
        append("Network · " + route)
        routeRevision += 1
        probeGeneration += 1
        probe()
    }

    private func audioRoute() {
        guard running else { return }
        let route = AVAudioSession.sharedInstance().currentRoute
        func label(_ port: AVAudioSessionPortDescription?) -> String {
            switch port?.portType {
            case .bluetoothA2DP, .bluetoothHFP, .bluetoothLE: return "Bluetooth"
            case .builtInReceiver, .builtInSpeaker, .builtInMic: return "Device"
            case nil: return "Off"
            default: return "Other"
            }
        }
        append("Mic · " + label(route.inputs.first) + " / Playback · " + label(route.outputs.first))
    }

    private func finishVideo() {
        if let videoStart { videoSeconds += max(0, uptime - videoStart) }
        videoStart = nil
        sentFrameInCurrentShare = false
    }

    private func append(_ label: String) {
        sequence += 1
        if entries.count >= 500 { entries.removeFirst() }
        entries.append(Entry(id: sequence, seconds: uptime - startTime, label: label))
    }

    init(
        internetSession: @escaping () -> URLSession = { URLSession(configuration: .ephemeral) },
        pathMonitor: @escaping () -> NWPathMonitor? = { NWPathMonitor() },
        notifications: NotificationCenter = .default,
        clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.internetSession = internetSession
        self.makePathMonitor = pathMonitor
        self.notifications = notifications
        self.clock = clock
    }

    private enum ProbeTarget {
        case internet, mac
        private struct Health: Decodable { let ok: Bool }

        func accepts(_ data: Data) -> Bool {
            guard data.count <= 4096 else { return false }
            switch self {
            case .mac: return (try? JSONDecoder().decode(Health.self, from: data))?.ok == true
            case .internet:
                guard let page = String(data: data, encoding: .utf8) else { return false }
                return page.range(of: #"<body>\s*success\s*</body>"#, options: [.regularExpression, .caseInsensitive]) != nil
            }
        }
    }

    private static func ping(_ url: URL, target: ProbeTarget, session: URLSession) async -> String {
        let began = ProcessInfo.processInfo.systemUptime
        do {
            let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
            let (data, response) = try await session.data(for: request)
            guard response.url == url, (response as? HTTPURLResponse)?.statusCode == 200, target.accepts(data) else {
                return "Unexpected response"
            }
            let ms = Int(1000 * (ProcessInfo.processInfo.systemUptime - began))
            return "OK · \(ms) ms"
        } catch {
            return "Unreachable"
        }
    }

    private func probeCamera(_ phase: String) {
        guard running else { cameraPhase = phase; return }
        if phase != cameraPhase {
            cameraPhase = phase
            phaseRevision += 1
            probeGeneration += 1
        }
        probe()
    }

    private func cancelProbes() {
        for key in checks.keys.sorted() {
            guard let sample = checks.removeValue(forKey: key) else { continue }
            sample.task.cancel()
            append(sample.label + " · interrupted")
        }
    }

    func probe() {
        guard probes, running else { return }
        let key = probeGeneration
        let phase = phaseRevision
        let path = routeRevision
        let label = String(format: "Probe from +%.2fs · %@ · %@", uptime - startTime, cameraPhase, route)
        guard checks[key] == nil else {
            append(label + " · skipped (duplicate)")
            return
        }
        guard checks.count < 6 else {
            append(label + " · skipped (capacity)")
            return
        }
        // No cookies, app credentials, pairing code or bearer token on either request.
        let internet = internetSession()
        let task = Task { [weak self, macURL, macSession] in
            defer { internet.invalidateAndCancel() }
            guard !Task.isCancelled, let dispatchPhase = self?.phaseRevision, let dispatchPath = self?.routeRevision
            else { return }
            async let web = Self.ping(
                URL(string: "https://www.apple.com/library/test/success.html")!, target: .internet, session: internet)
            var mac = "Unpaired"
            if let macURL, let macSession {
                mac = await Self.ping(macURL, target: .mac, session: macSession)
            }
            let result = await web
            guard let self, !Task.isCancelled, self.running, self.checks.removeValue(forKey: key) != nil else {
                return
            }
            // Compare revisions, not just the final label. A Wi-Fi → cellular
            // → Wi-Fi round trip can occur inside a single slow health check.
            var line = label + " · Internet \(result) / Mac \(mac)"
            if dispatchPath != path { line += " · route changed before dispatch" }
            if self.routeRevision != dispatchPath { line += " · route changed during check" }
            if dispatchPhase != phase { line += " · phase changed before dispatch" }
            if self.phaseRevision != dispatchPhase { line += " · phase changed during check" }
            self.append(line)
        }
        checks[key] = (label, task)
    }

    private var safeVersion: String {
        let number = firmware.first == "V" || firmware.first == "v" ? String(firmware.dropFirst()) : firmware
        let isVersion = number.range(of: #"^[0-9]{1,4}(\.[0-9]{1,4}){0,5}\z"#, options: .regularExpression) != nil
        // IPv4Address also parses short numbers such as a single release number.
        let parts = number.split(separator: ".")
        let address = parts.count == 4 && parts.allSatisfy { UInt8($0) != nil }
        return isVersion && !address ? number : "Unrecorded"
    }

    func stop() {
        guard running, let setup else { return }
        elapsed = Int(uptime - startTime)
        self.setup = nil
        finishVideo()
        timer?.cancel()
        timer = nil
        cancelProbes()
        pathObserver?.cancel()
        pathObserver = nil
        if let audioObserver { notifications.removeObserver(audioObserver) }
        audioObserver = nil
        let delta = phoneBattery?.finish() ?? "Unavailable"
        phoneBattery = nil
        UIDevice.current.isBatteryMonitoringEnabled = restoreBatteryMonitoring
        let batteries = "iPhone \(delta) · Glasses \(glassesChange)"
        startingGlassesBattery = nil
        append("Trial ended")
        totals.partial = totals.activeCalls > 0
        if totals.partial { totals.facts.partial = true }
        running = false

        #if targetEnvironment(simulator)
            let hardware = "Simulator"
        #else
            let hardware = "Physical iPhone"
        #endif
        let os = UIDevice.current.systemVersion
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        let system = "\(hardware) · iOS \(os) · build \(build) · DAT 1.2.0 · firmware \(setup.firmware)"
        let omitted = sequence > entries.count ? ["Earlier events omitted · \(sequence - entries.count)"] : []
        let report = Report(id: trialSequence, timed: timed, setup: setup, seconds: elapsed, outcome: observation,
                            hardware: system + "\nBuild transport \(Transport.build.rawValue)", battery: batteries,
                            videoSeconds: videoSeconds, totals: totals, timeline: omitted + entries.map(\.line))
        reports.insert(report, at: 0)
        if reports.count > 12 { reports.removeLast() }
    }

    func clear() {
        guard !running else { return }
        entries.removeAll()
        reports.removeAll()
        firmware = ""
        elapsed = 0
        totals = Totals()
    }

    var report: String {
        ([comparison] + history).joined(separator: "\n\n")
    }
}

struct FieldReportView: View {
    @ObservedObject var log: FieldLog

    var body: some View {
        Form {
            Section {
                if log.running {
                    LabeledContent("Trial elapsed", value: "\(log.elapsed) s · \(log.route)")
                    if let seconds = log.secondsRemaining {
                        Text("Measurement ends in \(seconds) s")
                            .monospacedDigit().accessibilityIdentifier("trialRemaining")
                    }
                    Text(log.mediaLine).font(.footnote)
                    Picker("Outcome", selection: $log.observation) {
                        ForEach(FieldLog.Observation.allCases, id: \.self) { item in Text(item.rawValue) }
                    }
                    if log.probes { Button("Check connection now") { log.probe() } }
                    Button("Finish trial", role: .destructive) { log.stop() }
                } else {
                    if let result = log.timedResult {
                        Picker("Last trial · \(result.seconds) s", selection: Binding(
                            get: { result.outcome }, set: { log.rate($0, trial: result.id) }
                        )) {
                            ForEach(FieldLog.Observation.allCases, id: \.self) { item in Text(item.rawValue) }
                        }
                        .pickerStyle(.menu)
                        .accessibilityIdentifier("lastTrialOutcome")
                    }
                    Picker("Mode", selection: $log.mode) {
                        ForEach(FieldLog.Mode.allCases, id: \.self) { item in Text(item.rawValue) }
                    }
                    Picker("Test path", selection: $log.transport) {
                        ForEach(FieldLog.Transport.allCases, id: \.self) { item in Text(item.rawValue) }
                    }
                    TextField("Firmware from Meta AI (optional)", text: $log.firmware)
                        .keyboardType(.numbersAndPunctuation)
                        .onChange(of: log.firmware) { _, value in
                            if value.count > 30 { log.firmware = "" }
                        }
                    Toggle("Weak signal trial", isOn: $log.weakSignal)
                    Toggle("Mac asleep trial", isOn: $log.macAsleep)
                    Toggle("Two-minute timer", isOn: $log.twoMinuteTrial)
                        .accessibilityIdentifier("trialTimer")
                    Toggle("Check connectivity", isOn: $log.probes)
                    if log.probes {
                        Text(
                            log.macAvailable
                                ? "Contact Apple’s test page and your Mac at startup, every 20 seconds and around camera or network changes."
                                : "Only Apple’s test page will be checked. Pair your Mac to add its health check."
                        )
                        .font(.footnote).foregroundStyle(.secondary)
                    }
                    Button("Start trial") { log.start() }
                }
            } header: {
                Text("Field test")
            } footer: {
                if log.secondsRemaining != nil || (!log.running && log.twoMinuteTrial) {
                    Text("The timer ends measurement only. Close the camera and end Live yourself before time runs out. Charges continue during a call. Rate the trial here before starting another.")
                } else {
                    Text(log.running
                         ? "End Live before finishing. Rate the result here and wait for final usage before exporting. Measurement stops after 20 minutes."
                         : "Start the trial before Live. These labels do not switch networks or cameras. Use the timer to compare two-minute runs.")
                }
            }
            let history = log.rows
            if !history.isEmpty {
                Section {
                    Text(log.comparison).font(.footnote)
                    ForEach(history.indices, id: \.self) { index in
                        let row = history[index]
                        NavigationLink {
                            ScrollView {
                                Text(row.text)
                                    .font(.system(.footnote, design: .monospaced))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .textSelection(.enabled).padding()
                            }.navigationTitle("Trial report")
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(row.title).font(.subheadline.bold())
                                Text(row.details).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Text("Sharing includes all listed trials and their comparison. Clearing reports leaves shared copies and Meta diagnostics untouched.")
                        .font(.footnote).foregroundStyle(.secondary)
                    ShareLink(item: log.report) { Label("Share completed trials", systemImage: "square.and.arrow.up") }
                    Button("Clear reports", role: .destructive) { log.clear() }.disabled(log.running)
                } header: {
                    Text("Compare trials")
                } footer: {
                    Text(
                        "Medians use at least two Clear runs with the same setup, camera, stable route and duration in whole seconds. Repeat the same question. Only the last 12 trials stay in memory. No addresses, recordings, credentials or transcripts are exported. Prepared images are queued JPEGs. RTP counts sampled call payload, excluding network overhead. Live costs estimate $0.05 per audio minute plus $0.02 while sharing video. Transcript timing may differ from spoken audio."
                    )
                }
            }
            if log.running {
                Section("Recent events") {
                    ForEach(log.entries.suffix(20).reversed()) { item in
                        Text(item.line).font(.system(.footnote, design: .monospaced))
                    }
                }
            }
        }
        .navigationTitle("Field tests")
        .navigationBarTitleDisplayMode(.inline)
    }
}
