import Foundation

/// Fixed-size, allowlisted evidence. It must outlive eviction from the event timeline.
struct TrialSummary {
    struct Setup: Hashable {
        let mode: FieldLog.Mode
        let transport: FieldLog.Transport
        let macAsleep: Bool
        let weakSignal: Bool
        let probes: Bool
        let firmware: String

        var description: String {
            "\(transport.rawValue) planned · Mac sleep trial \(macAsleep ? "yes" : "no") · weak signal \(weakSignal ? "yes" : "no") · probes \(probes ? "on" : "off")"
        }
    }

    struct Match: Hashable {
        let setup: Setup
        let seconds: Int
        let camera: LensSource
        let network: FieldLog.Network
        var title: String {
            "\(camera.rawValue) · \(network.rawValue) · \(setup.mode.rawValue) · \(seconds) s"
        }
    }

    struct Times {
        var frame: Int?
        var result: Int?
        var transcript: Int?
        var playback: Int?

        static func describe(_ values: [Times], counts: Bool = true) -> String {
            func metric(_ name: String, _ key: KeyPath<Times, Int?>) -> String? {
                let sorted = values.compactMap { $0[keyPath: key] }.sorted()
                let n = sorted.count
                guard n > 0 else { return nil }
                let pair = sorted[(n - 1) / 2] + sorted[n / 2]
                let median = "\(pair / 2)" + (pair.isMultiple(of: 2) ? "" : ".5")
                return "\(name) \(median) ms" + (counts ? " (n=\(n))" : "")
            }
            return [
                metric("Frame", \.frame), metric("Result", \.result),
                metric("Transcript", \.transcript), metric("Playback", \.playback),
            ].compactMap { $0 }.joined(separator: " · ")
        }
    }

    var times = Times()
    var networks = Set<FieldLog.Network>()
    var cameras = Set<LensSource>()
    var opened: LensSource?
    var openings = 0
    var selected: LensSource?
    var submission: LensSource?
    private var requestedDuringCall = false
    private var selectedDuringCall = false
    var submittedDuringCall = false
    var tasks = 0
    var calls = 0
    var video = false
    var sharedFrame = false
    var interrupted = false
    var partial = false
    var draft = false
    var macChanged = false
    private var workBeforeRoute = false

    var route: String {
        let camera = cameras.count > 1 ? "Mixed cameras" : cameras.first?.rawValue ?? "No camera"
        let path = networks.count > 1 ? "Route changed"
            : workBeforeRoute ? "Route unobserved at start" : networks.first?.rawValue ?? "Route unobserved"
        return camera + " · " + path
    }

    mutating func record(_ event: String, live: Bool = false) {
        switch event {
        case "Opening iPhone", "Opening Glasses":
            beginWork()
            let camera: LensSource = event == "Opening Glasses" ? .glasses : .phone
            openings += 1
            cameras.insert(camera)
            opened = camera
        case "Closed iPhone", "Closed Glasses": opened = nil
        case "Still requested": requestedDuringCall = live
        case "Frame selected · iPhone", "Frame selected · Glasses":
            selected = event == "Frame selected · Glasses" ? .glasses : .phone
            // The permission check can finish after a call starts or stops.
            selectedDuringCall = requestedDuringCall && live
            requestedDuringCall = false
        case "Live video started": video = true
        case "Task submitted":
            beginWork()
            tasks += 1
        case "Task failed", "Task cancelled", "Audio interrupted", "Glasses disconnected",
            "Stale preview · video rejected", "Stale preview · still rejected",
            "App backgrounded", "Audio device removed", "Call failed", "Camera interrupted", "Mac unavailable":
            interrupted = true
        default: break
        }
    }

    mutating func beginWork() {
        if networks.isEmpty { workBeforeRoute = true }
    }

    mutating func timing(_ metric: String, _ milliseconds: Int) {
        switch metric {
        case "iPhone first frame" where opened == .phone, "Glasses first frame" where opened == .glasses:
            if times.frame == nil { times.frame = milliseconds }
        case "Time to task result":
            if times.result == nil { times.result = milliseconds }
        case "Time to live reply":
            if times.transcript == nil { times.transcript = milliseconds }
        case "Time to spoken reply":
            if times.playback == nil { times.playback = milliseconds }
        default: break
        }
    }

    func failed(_ outcome: FieldLog.Observation) -> Bool {
        interrupted || outcome == .failed || outcome == .interrupted
    }

    /// Keep failures, mixed workloads and missing measurements visible as individual reports.
    func exclusion(setup: Setup, seconds: Int, outcome: FieldLog.Observation, completeLive: Bool,
                   imageBytes: Int, videoSeconds: Double) -> String? {
        if failed(outcome) { return "Failed or interrupted" }
        if partial || opened != nil { return "Partial capture or call" }
        if macChanged { return "Mac pairing changed" }
        if workBeforeRoute { return "Work began before network observation" }
        guard let camera = cameras.first, times.frame != nil else { return "No timed frame" }
        guard cameras.count == 1, openings == 1 else { return "Multiple camera attempts" }
        guard networks.count == 1, networks.first == .wifi || networks.first == .cellular else {
            return "No stable Wi-Fi or cellular path"
        }
        guard outcome == .clear else { return "Requires a Clear outcome" }
        guard seconds > 0 else { return "Under one second" }
        if setup.mode != .snapshot {
            guard calls == 1, completeLive else { return "Needs one call with usage and RTP" }
            guard times.transcript != nil else { return "Missing Live reply" }
        }
        if setup.mode == .video {
            guard video, sharedFrame, videoSeconds > 0 else { return "No shared frame" }
            guard tasks == 0, selected == nil else { return "Video with a separate task or still" }
        } else {
            guard !video, setup.mode == .voice || calls == 0 else { return "Mode mismatch" }
            guard tasks == 1, !draft else { return "Needs one read-only task" }
            guard imageBytes > 0, selected == camera, submission == camera else { return "Unconfirmed image source" }
            guard times.result != nil else { return "Missing task result" }
            if setup.mode == .voice {
                guard submittedDuringCall else { return "No still submitted during Live" }
                guard selectedDuringCall else { return "No still captured during Live" }
            }
        }
        return nil
    }
}
