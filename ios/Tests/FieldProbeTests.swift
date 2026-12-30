#if DEBUG
    import AVFAudio
    import Network
    import XCTest
    @testable import CodexDisplay

    /// Both probe sessions intercept every request. Hold the private endpoint
    /// so a complete capture cycle can occur while the baseline is pending.
    private class ProbeProtocol: URLProtocol {
        @MainActor static var handlers: [String: (ProbeProtocol) -> Void] = [:]
        var internetBody: String { "<HTML><HEAD><TITLE>Success</TITLE></HEAD><BODY>Success</BODY></HTML>" }

        static func session() -> URLSession {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [self]
            return URLSession(configuration: config)
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        override func startLoading() {
            Task { @MainActor in
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
                XCTAssertNil(request.httpBody)
                if request.url?.host == "www.apple.com" {
                    XCTAssertEqual(request.url?.path, "/library/test/success.html")
                    reply(200, body: internetBody)
                } else if let host = request.url?.host, let handle = Self.handlers[host] {
                    XCTAssertEqual(request.url?.path, "/health")
                    handle(self)
                } else {
                    client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
                }
            }
        }

        func reply(_ status: Int, body: String = #"{"ok":true}"#, path: String? = nil) {
            var url = request.url!
            if let path { url = url.deletingLastPathComponent().appendingPathComponent(path) }
            let response = HTTPURLResponse(
                url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private final class CaptivePortalProtocol: ProbeProtocol {
        override var internetBody: String { "<HTML><HEAD><TITLE>Sign in</TITLE></HEAD><BODY>Guest login</BODY></HTML>" }
    }

    @MainActor
    private final class ProbeFixture {
        let log: FieldLog
        let host = UUID().uuidString.lowercased() + ".invalid"
        var held = [ProbeProtocol]()

        init(internetSession: @escaping () -> URLSession = ProbeProtocol.session, controlledPath: Bool = false,
             clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }) {
            log = FieldLog(internetSession: internetSession, pathMonitor: { controlledPath ? nil : NWPathMonitor() },
                           clock: clock)
            ProbeProtocol.handlers[host] = { [weak self] in self?.held.append($0) }
            log.monitor(address: URL(string: "https://" + host), session: ProbeProtocol.session())
        }

        func close() {
            log.stop()
            log.monitor(address: nil, session: nil)
            ProbeProtocol.handlers.removeValue(forKey: host)
        }

        func firstSample(body: String, path: String? = nil) async throws -> String {
            log.probes = true
            log.start()
            try await wait { !held.isEmpty }
            held[0].reply(200, body: body, path: path)
            try await wait { log.entries.contains { $0.label.contains(" / Mac ") } }
            return try XCTUnwrap(log.entries.first { $0.label.contains(" / Mac ") }).label
        }

        func wait(file: StaticString = #filePath, line: UInt = #line, until ready: () -> Bool) async throws {
            for _ in 0..<150 {
                if ready() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("Expected probe state was never reached.", file: file, line: line)
            throw URLError(.timedOut)
        }
    }

    final class FieldProbeTests: XCTestCase {
        @MainActor
        func testDelayedTicksSampleEachDueIntervalOnceWithoutReplayingMissedProbes() async throws {
            let start = 1_007.0
            var now = start
            let fixture = ProbeFixture(controlledPath: true, clock: { now })
            defer { fixture.close() }
            let log = fixture.log
            log.probes = true
            log.start()
            log.observeNetwork(.wifi)

            // The first path provides the baseline. A delayed wake at 83 s
            // crosses three boundaries, but can only sample the current path.
            let schedule: [[Int]] = [[], [19, 21], [22, 39, 83], [84, 99, 100]]
            for (index, wakes) in schedule.enumerated() {
                for seconds in wakes {
                    now = start + Double(seconds)
                    log.tick()
                }
                try await fixture.wait { fixture.held.count == index + 1 }
                fixture.held[index].reply(200)
                try await fixture.wait { log.entries.filter { $0.label.contains("Mac OK") }.count == index + 1 }
            }
            // Repeat the same second after the previous request has finished.
            log.tick()
            log.stop()
            let samples = log.entries.filter { $0.label.hasPrefix("Probe from") }
            XCTAssertEqual(samples.count, 4)
            for (sample, second) in zip(samples, [0, 21, 83, 100]) {
                XCTAssertTrue(sample.label.hasPrefix(String(format: "Probe from +%.2fs", Double(second))))
                XCTAssertTrue(sample.label.contains("Internet OK") && sample.label.contains("Mac OK"))
            }
        }

        @MainActor
        func testChangingMacWithoutProbesExcludesAnOtherwiseClearTrial() {
            var now = 0.0
            let fixture = ProbeFixture(controlledPath: true, clock: { now })
            defer { fixture.close() }
            let log = fixture.log
            let replacement = UUID().uuidString.lowercased() + ".invalid"
            for changeMac in [false, true] {
                log.start()
                log.observeNetwork(.wifi)
                log.record("Opening iPhone")
                log.record("iPhone first frame · 40 ms")
                if changeMac {
                    log.monitor(address: URL(string: "https://" + replacement), session: ProbeProtocol.session())
                }
                log.record("Closed iPhone")
                log.record("Frame selected · iPhone")
                log.recordTaskEvent("Task submitted", source: .phone)
                log.recordTaskEvent("Media payload · 321 B")
                log.recordTaskEvent("Time to task result · 600 ms")
                log.observation = .clear
                now += 120
                log.stop()
            }
            XCTAssertTrue(log.history[0].contains("Mac pairing changed"))
            XCTAssertFalse(log.history[0].contains("Eligible for comparison"))
            XCTAssertTrue(log.history[1].contains("Eligible for comparison"))
            XCTAssertTrue(log.comparison.contains("Eligible 1 of 2"))
            XCTAssertFalse(log.comparison.contains("Matched runs"))
            XCTAssertFalse(log.report.contains(fixture.host) || log.report.contains(replacement))
            XCTAssertFalse(log.report.contains("Probe from"))
            XCTAssertTrue(fixture.held.isEmpty)
        }

        @MainActor
        func testNetworkRoundTripInvalidatesAProbeEvenWhenTheFinalPathMatches() async throws {
            let fixture = ProbeFixture(controlledPath: true)
            defer { fixture.close() }
            let log = fixture.log
            log.probes = true
            log.start()
            log.observeNetwork(.wifi)
            try await fixture.wait { fixture.held.count == 1 }
            log.observeNetwork(.cellular)
            log.observeNetwork(.offline)
            log.observeNetwork(.wifi)
            try await fixture.wait { fixture.held.count == 4 }
            for request in fixture.held.reversed() { request.reply(200) }
            try await fixture.wait { log.entries.filter { $0.label.contains("Mac OK") }.count == 4 }
            log.stop()
            let results = log.entries.filter { $0.label.contains("Mac OK") }
            XCTAssertEqual(results.filter { $0.label.contains("route changed before dispatch") }.count, 2)
            XCTAssertEqual(results.filter { $0.label.contains("route changed during check") }.count, 1)
            let stable = results.filter { !$0.label.contains("route changed") }
            XCTAssertEqual(stable.count, 1)
            XCTAssertTrue(stable.first?.label.contains("Wi-Fi") == true)
            XCTAssertFalse(log.report.contains(fixture.host))
        }

        @MainActor
        func testRemovedAudioDeviceStaysInItsTrialWithoutDeviceDetails() async throws {
            let center = NotificationCenter()
            let log = FieldLog(pathMonitor: { nil }, notifications: center)
            log.start()
            center.post(name: AVAudioSession.routeChangeNotification, object: nil, userInfo: [
                AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
                "device": "Private headset name",
            ])
            log.stop()
            log.start()
            await Task.yield()
            log.stop()
            XCTAssertTrue(log.history[1].contains("Audio device removed"))
            XCTAssertFalse(log.history[0].contains("Audio device removed"))
            XCTAssertFalse(log.report.contains("Private headset name"))
        }

        #if targetEnvironment(simulator)
            @MainActor
            func testGuidedCameraAndViewfinderEachReportOneCompleteCycle() async throws {
                let studio = Studio(speech: Speech(io: SilentSpeechIO()), phone: SyntheticPhoneInput())
                let glasses = studio.glasses
                let log = studio.log
                addTeardownBlock { await glasses.removeMock() }
                defer {
                    studio.goPrivate()
                    log.stop()
                }
                await glasses.enableMock()
                log.start()
                // The setup screen owns DAT directly without the main viewfinder.
                await glasses.startCamera()
                try await waitUntil { glasses.streaming }
                glasses.stopCamera()
                studio.selectCamera(.glasses)
                await studio.finder.start()
                try await waitUntil { studio.finder.image != nil }
                studio.finder.stop()
                log.stop()
                for event in ["Opening Glasses", "Glasses first frame", "Closed Glasses"] {
                    XCTAssertEqual(log.entries.filter { $0.label.hasPrefix(event) }.count, 2, event)
                }
            }
        #endif

        @MainActor
        func testMacProbeRequiresPositiveHealthJSONAtRequestedPath() async throws {
            let samples: [(body: String, path: String?, expected: String)] = [
                (#"{"ready":true}"#, nil, "Mac Unexpected response"),
                (#"{"ok":false}"#, nil, "Mac Unexpected response"),
                (#"{"ok":true}"#, "login", "Mac Unexpected response"),
                (#"{"ok":true}"#, nil, "Mac OK"),
            ]
            for sample in samples {
                let fixture = ProbeFixture()
                defer { fixture.close() }
                let label = try await fixture.firstSample(body: sample.body, path: sample.path)
                XCTAssertTrue(label.contains("Internet OK"))
                XCTAssertTrue(label.contains(sample.expected), label)
                XCTAssertFalse(label.contains("phase changed"))
            }
        }

        @MainActor
        func testInternetProbeRejectsCaptivePortalWithHTTP200() async throws {
            let fixture = ProbeFixture(internetSession: CaptivePortalProtocol.session)
            defer { fixture.close() }
            let label = try await fixture.firstSample(body: #"{"ok":true}"#)
            XCTAssertTrue(label.contains("Internet Unexpected response"), label)
            XCTAssertTrue(label.contains("Mac OK"))
            XCTAssertFalse(label.contains("Guest login"))
        }

        @MainActor
        func testFirstFrameFromPretrialOpeningDoesNotTimeThisTrial() async throws {
            let fixture = ProbeFixture()
            defer { fixture.close() }
            let log = fixture.log
            log.probes = true
            log.record("Opening iPhone")
            log.start()
            try await fixture.wait { fixture.held.count == 1 }
            log.record("iPhone first frame · 1742 ms")
            try await fixture.wait { fixture.held.count == 2 }
            for request in fixture.held { request.reply(200) }
            try await fixture.wait { log.entries.filter { $0.label.contains("Mac OK") }.count == 2 }
            XCTAssertTrue(log.entries.contains { $0.label.contains("During iPhone") && $0.label.contains("Mac OK") })
            log.record("Closed iPhone")
            log.record("Opening iPhone")
            log.record("iPhone first frame · 37 ms")
            log.record("Closed iPhone")
            log.stop()
            XCTAssertFalse(log.report.contains("Before capture"))
            XCTAssertFalse(log.report.contains("iPhone first frame · 1742 ms"))
            XCTAssertTrue(log.report.contains("iPhone first frame · 37 ms"))
        }

        @MainActor
        func testInFlightCameraProbeMarksPhaseChangeOnlyAfterDispatch() async throws {
            let fixture = ProbeFixture()
            defer { fixture.close() }
            let log = fixture.log
            log.probes = true
            log.record("Opening Glasses")
            log.record("Glasses first frame · 25 ms")
            log.start()
            try await fixture.wait { fixture.held.count == 1 }
            log.record("Closed Glasses")
            try await fixture.wait { fixture.held.count == 2 }
            for request in fixture.held.reversed() { request.reply(200) }
            try await fixture.wait { log.entries.filter { $0.label.contains("Mac OK") }.count == 2 }
            let samples = log.entries.filter { $0.label.contains("Mac OK") }
            let during = try XCTUnwrap(samples.first { $0.label.contains("During Glasses") })
            let after = try XCTUnwrap(samples.first { $0.label.contains("After Glasses") })
            XCTAssertTrue(during.label.hasSuffix("phase changed during check"), during.label)
            XCTAssertFalse(after.label.contains("phase changed"), after.label)
        }

        @MainActor
        func testAlreadyRunningCaptureCannotSupplyABeforeSample() async throws {
            let fixture = ProbeFixture()
            defer { fixture.close() }
            let log = fixture.log
            log.probes = true
            log.record("Opening Glasses")
            log.record("Glasses first frame · 71 ms")
            log.start()
            try await fixture.wait { fixture.held.count == 1 }
            fixture.held[0].reply(200)
            try await fixture.wait { log.entries.contains { $0.label.contains("Mac OK") } }
            log.stop()
            XCTAssertTrue(log.report.contains("During Glasses"))
            XCTAssertFalse(log.report.contains("Before capture"))
            XCTAssertFalse(log.report.contains("Glasses first frame · 71 ms"))
        }

        @MainActor
        func testShortCaptureHasDistinctSamplesWhileBaselineIsSlow() async throws {
            let fixture = ProbeFixture()
            defer { fixture.close() }
            let log = fixture.log
            log.probes = true
            log.start()
            try await fixture.wait { !fixture.held.isEmpty && log.route != "Waiting" }
            let path = log.route
            log.record("Opening Glasses")
            log.record("Glasses first frame · 37 ms")
            log.record("Closed Glasses")
            try await fixture.wait { fixture.held.count == 4 }
            for request in fixture.held.reversed() { request.reply(200) }
            try await fixture.wait { log.entries.filter { $0.label.contains("Mac OK") }.count == 4 }
            log.stop()
            let samples = log.entries.filter { $0.label.contains("Probe from") }
            for phase in ["Before capture", "Opening Glasses", "During Glasses", "After Glasses"] {
                let entry = try XCTUnwrap(samples.first { $0.label.contains(phase + " · " + path) })
                XCTAssertTrue(entry.label.contains("Internet OK"))
                XCTAssertTrue(entry.label.contains("Mac OK"))
                switch phase {
                case "Before capture":
                    XCTAssertTrue(entry.label.hasSuffix("phase changed during check"), entry.label)
                case "Opening Glasses", "During Glasses":
                    XCTAssertTrue(entry.label.hasSuffix("phase changed before dispatch"), entry.label)
                default:
                    XCTAssertFalse(entry.label.contains("phase changed"), entry.label)
                }
            }
            XCTAssertFalse(log.report.contains(fixture.host))
            XCTAssertFalse(log.report.contains("www.apple.com"))
        }

        @MainActor
        func testDuplicateAndExcessRequestsAreBoundedAndInterruptedSamplesStayInTheirTrial() async throws {
            let fixture = ProbeFixture()
            defer { fixture.close() }
            let log = fixture.log
            log.probes = true
            log.start()
            try await fixture.wait { fixture.held.count == 1 }
            log.probe()
            log.probe()
            for _ in 0..<4 {
                log.record("Opening iPhone")
                log.record("iPhone first frame · 15 ms")
                log.record("Closed iPhone")
            }
            try await fixture.wait { fixture.held.count == 6 }
            log.stop()
            XCTAssertEqual(log.entries.filter { $0.label.contains("interrupted") }.count, 6)
            XCTAssertTrue(log.report.contains("duplicate"))
            XCTAssertTrue(log.report.contains("capacity"))
            log.probes = false
            log.start()
            log.record("Opening Glasses")
            log.probe()
            try await fixture.wait { log.route != "Waiting" }
            log.stop()
            XCTAssertEqual(fixture.held.count, 6)
            XCTAssertFalse(try XCTUnwrap(log.history.first).contains("Probe"))
        }

        @MainActor
        func testChecksAreOptInAndMissingMacIsSeparateFromAnUnexpectedResponse() async throws {
            let fixture = ProbeFixture()
            defer { fixture.close() }
            let log = fixture.log
            XCTAssertFalse(log.probes)
            log.start()
            log.probe()
            try await fixture.wait { log.route != "Waiting" }
            log.stop()
            XCTAssertTrue(fixture.held.isEmpty)
            XCTAssertFalse(log.report.contains("Probe from"))

            log.probes = true
            log.start()
            try await fixture.wait { fixture.held.count == 1 }
            fixture.held[0].reply(503)
            try await fixture.wait { log.entries.contains { $0.label.contains("Mac Unexpected response") } }
            log.monitor(address: nil, session: nil)
            try await fixture.wait { log.entries.contains { $0.label.contains("Mac Unpaired") } }
            log.stop()
            XCTAssertFalse(log.report.contains(fixture.host))
        }
    }
#endif
