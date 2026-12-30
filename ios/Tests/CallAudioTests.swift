#if DEBUG
    import AVFoundation
    import XCTest
    @testable import CodexDisplay

    /// Drives the production route checks without touching a system audio session.
    @MainActor
    final class SilentCallDevice: LiveAudioDevice {
        var headsetOutputs: Set<String>? = ["A"]
        var inputIDs: Set<String> = ["mic"]
        var switchedToHandsFree = false
        var permission: () async -> Bool = { true }
        var onPrepare: (() async -> Void)?
        private(set) var prepared = [Bool]()
        private(set) var stops = 0
        private(set) var activations = 0
        var enabled = false {
            didSet { if enabled && !oldValue { activations += 1 } }
        }

        func requestPermission() async -> Bool { await permission() }
        func prepare(preferHeadset: Bool) async throws {
            prepared.append(preferHeadset)
            await onPrepare?()
        }
        func stop() {
            enabled = false
            stops += 1
        }
    }

    @MainActor
    private final class CallAudioFixture {
        let center = NotificationCenter()
        let device = SilentCallDevice()
        let audio: CallAudio
        private(set) var failures = [CallAudio.AudioFailure]()

        init() {
            audio = CallAudio(device: device, notifications: center)
            audio.onFailure = { [weak self] reason in
                self?.failures.append(reason)
                self?.audio.stop()
            }
        }

        func prepare() async throws {
            try await audio.requestPermission()
            try await audio.prepare(requireHeadset: false)
        }

        func route(_ reason: AVAudioSession.RouteChangeReason = .categoryChange) {
            center.post(
                name: AVAudioSession.routeChangeNotification, object: nil,
                userInfo: [AVAudioSessionRouteChangeReasonKey: reason.rawValue])
        }

        func interrupt(_ type: AVAudioSession.InterruptionType = .began) {
            center.post(
                name: AVAudioSession.interruptionNotification, object: nil,
                userInfo: [AVAudioSessionInterruptionTypeKey: type.rawValue])
        }
    }

    final class CallAudioTests: XCTestCase {
        func testBluetoothSetupRequiresBothHandsFreePortsBeforeEnablingMedia() {
            typealias Port = AVAudioSession.Port
            let partial: [([Port], [Port])] = [
                ([.builtInMic], [.bluetoothA2DP]), ([.builtInMic], [.bluetoothHFP]),
                ([.bluetoothHFP], [.bluetoothA2DP]), ([], [.bluetoothHFP]),
                ([.bluetoothHFP], [.bluetoothHFP, .builtInSpeaker]),
            ]
            for (inputs, outputs) in partial {
                XCTAssertFalse(HeadsetRoute.readyForVoice(expectingHandsFree: true, inputs: inputs, outputs: outputs))
            }
            XCTAssertTrue(
                HeadsetRoute.readyForVoice(
                    expectingHandsFree: true, inputs: [.bluetoothHFP], outputs: [.bluetoothHFP]))
            XCTAssertTrue(
                HeadsetRoute.readyForVoice(
                    expectingHandsFree: false, inputs: [.builtInMic], outputs: [.headphones]))
            XCTAssertTrue(
                HeadsetRoute.readyForVoice(
                    expectingHandsFree: false, inputs: [.builtInMic], outputs: [.builtInReceiver]))
        }

        @MainActor
        func testInterruptionWhileWaitingForHandsFreeCannotReactivateAudio() async {
            let call = CallAudioFixture()
            defer { call.audio.stop() }
            call.device.onPrepare = { [weak call] in
                call?.interrupt()
                await Task.yield()
                call?.device.switchedToHandsFree = true
                call?.device.headsetOutputs = ["A-HFP"]
            }
            do {
                try await call.prepare()
                XCTFail("The interrupted session finished preparing.")
            } catch {
                XCTAssertTrue(error is CancellationError)
            }
            XCTAssertEqual(call.failures, [.interruption])
            XCTAssertThrowsError(try call.audio.begin())
            XCTAssertEqual(call.device.stops, 1)
            XCTAssertEqual(call.device.activations, 0)
        }

        @MainActor
        func testMissingRequiredHeadsetOrMicrophoneNeverStartsMedia() async {
            for missingHeadset in [false, true] {
                let call = CallAudioFixture()
                defer { call.audio.stop() }
                if missingHeadset { call.device.headsetOutputs = nil } else { call.device.inputIDs = [] }
                do {
                    try await call.audio.requestPermission()
                    try await call.audio.prepare(requireHeadset: true)
                    XCTFail("The call accepted an incomplete audio route.")
                } catch CallAudio.AudioFailure.route {} catch { XCTFail("Expected a route error.") }
                XCTAssertEqual(call.device.prepared, [true])
                XCTAssertThrowsError(try call.audio.begin())
                XCTAssertEqual(call.device.activations, 0)
            }
        }

        @MainActor
        func testStoppedPermissionCannotStartOrReportANewCallFailure() async {
            let call = CallAudioFixture()
            call.device.permission = { [weak call] in
                call?.audio.stop()
                await Task.yield()
                call?.interrupt()
                return true
            }
            do {
                try await call.prepare()
                XCTFail("A stopped call reached audio preparation.")
            } catch {
                XCTAssertTrue(error is CancellationError)
            }
            XCTAssertTrue(call.failures.isEmpty && call.device.prepared.isEmpty)
            XCTAssertEqual(call.device.activations, 0)
        }

        @MainActor
        func testPermissionRejectsLostOrReplacedHeadsetWithoutNotification() async throws {
            let replacements: [Set<String>?] = [nil, ["B"]]
            for destination in replacements {
                let call = CallAudioFixture()
                defer { call.audio.stop() }
                call.device.permission = { [weak call] in
                    call?.device.headsetOutputs = destination
                    return true
                }
                do {
                    try await call.prepare()
                    XCTFail("A changed headset reached audio preparation.")
                } catch CallAudio.AudioFailure.route {}
                XCTAssertTrue(call.device.prepared.isEmpty)
                XCTAssertEqual(call.device.activations, 0)
            }
        }

        @MainActor
        func testPermissionCannotOutliveRemovalInterruptionOrReset() async {
            let events: [(CallAudioFixture) -> Void] = [
                { $0.route(.oldDeviceUnavailable) },
                { $0.interrupt() },
                { $0.center.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil) },
            ]
            for event in events {
                let call = CallAudioFixture()
                defer { call.audio.stop() }
                call.device.permission = { [weak call] in
                    if let call { event(call) }
                    return true
                }
                do {
                    try await call.prepare()
                    XCTFail("A late permission grant restarted the interrupted call.")
                } catch {
                    XCTAssertEqual(call.failures.count, 1)
                }
                XCTAssertTrue(call.device.prepared.isEmpty)
                XCTAssertEqual(call.device.activations, 0)
            }
        }

        @MainActor
        func testRemovalDuringSetupBlocksLateStartEvenAfterReconnect() async throws {
            let call = CallAudioFixture()
            defer { call.audio.stop() }
            try await call.prepare()
            try call.audio.checkRequiredRoute()
            call.device.headsetOutputs = nil
            call.device.headsetOutputs = ["A"]
            call.route(.oldDeviceUnavailable)
            XCTAssertEqual(call.failures, [.route])
            XCTAssertThrowsError(try call.audio.begin())
            XCTAssertEqual(call.device.activations, 0)
        }

        @MainActor
        func testFirstRouteCheckRejectsSwapAfterPreparation() async throws {
            let call = CallAudioFixture()
            defer { call.audio.stop() }
            try await call.prepare()
            call.device.headsetOutputs = ["B"]
            XCTAssertThrowsError(try call.audio.checkRequiredRoute())
            XCTAssertThrowsError(try call.audio.begin())
            XCTAssertEqual(call.device.activations, 0)
        }

        @MainActor
        func testActiveInputOrHeadsetChangeStopsAudioUntilRetry() async throws {
            for changeMic in [true, false] {
                let call = CallAudioFixture()
                defer { call.audio.stop() }
                try await call.prepare()
                try call.audio.begin()
                XCTAssertTrue(call.device.enabled)
                if changeMic {
                    call.device.inputIDs = ["another mic"]
                } else {
                    call.device.headsetOutputs = ["B"]
                }
                call.route()
                XCTAssertFalse(call.device.enabled)
                call.device.inputIDs = ["mic"]
                call.device.headsetOutputs = ["A"]
                call.route()
                XCTAssertEqual(call.failures, [.route])
                XCTAssertThrowsError(try call.audio.begin())
                XCTAssertEqual(call.device.activations, 1)
            }
        }

        @MainActor
        func testInterruptionStopsPlaybackWithoutAutomaticResume() async throws {
            let call = CallAudioFixture()
            defer { call.audio.stop() }
            try await call.prepare()
            try call.audio.begin()
            call.interrupt()
            XCTAssertFalse(call.device.enabled)
            call.interrupt(.ended)
            call.route()
            XCTAssertEqual(call.failures, [.interruption])
            XCTAssertFalse(call.device.enabled)
            XCTAssertEqual(call.device.activations, 1)
        }

        @MainActor
        func testPhoneCallAdoptsAndProtectsFirstHeadset() async throws {
            let call = CallAudioFixture()
            defer { call.audio.stop() }
            call.device.headsetOutputs = nil
            try await call.prepare()
            try call.audio.begin()
            XCTAssertFalse(call.audio.privateRoute)
            call.device.headsetOutputs = ["A"]
            call.device.inputIDs = ["headset mic"]
            call.route(.newDeviceAvailable)
            XCTAssertTrue(call.device.enabled && call.audio.privateRoute)
            call.device.headsetOutputs = nil
            call.route()
            XCTAssertEqual(call.failures, [.route])
            XCTAssertFalse(call.device.enabled)
        }

        @MainActor
        func testOnlyVerifiedHandsFreeTransitionCanChangeHeadsetDuringPreparation() async throws {
            for confirmed in [false, true] {
                let call = CallAudioFixture()
                defer { call.audio.stop() }
                call.device.onPrepare = { [weak call] in
                    call?.device.headsetOutputs = ["A-HFP"]
                    call?.device.switchedToHandsFree = confirmed
                }
                do {
                    try await call.prepare()
                    try call.audio.begin()
                } catch CallAudio.AudioFailure.route {
                    XCTAssertFalse(confirmed)
                }
                XCTAssertEqual(call.device.enabled, confirmed)
                XCTAssertEqual(call.device.activations, confirmed ? 1 : 0)
            }
        }

        @MainActor
        func testUnchangedRoutePlaysUntilExplicitStop() async throws {
            let call = CallAudioFixture()
            defer { call.audio.stop() }
            try await call.prepare()
            XCTAssertEqual(call.device.prepared, [true])
            XCTAssertFalse(call.device.enabled)
            call.route()
            try call.audio.begin()
            call.route()
            XCTAssertTrue(call.audio.privateRoute && call.device.enabled)
            call.audio.stop()
            call.interrupt()
            call.route(.oldDeviceUnavailable)
            XCTAssertTrue(call.failures.isEmpty)
            XCTAssertFalse(call.device.enabled)
            XCTAssertEqual(call.device.activations, 1)
        }
    }
#endif
