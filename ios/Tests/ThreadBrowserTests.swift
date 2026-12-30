#if DEBUG
import XCTest
@testable import CodexDisplay

@MainActor
final class ThreadBrowserTests: XCTestCase {
    func testOpenOnMacPreservesPagingAndSuppressesEvenAnUnexpectedTicket() async throws {
        let io = SilentSpeechIO()
        let browser = ThreadBrowser()
        let answer = String(repeating: "a", count: 86) + "last"
        let voice = ThreadVoice(speech: Speech(io: io), open: { [rows] id in
            if id == rows[1].id {
                return ThreadDetail(id: id, answer: "Available", ticket: UUID())
            }
            let json = #"{"id":"\#(id)","answer":"\#(answer)","writerActive":true,"ticket":"\#(UUID())"}"#
            return try JSONDecoder().decode(ThreadDetail.self, from: Data(json.utf8))
        }, send: { _, _, _ in XCTFail("Unexpected send"); return "" })
        browser.start(rows, voice: voice) { _ in nil }
        defer { browser.stop() }
        func tap(_ action: ThreadAction) { browser.tap(action, on: browser.screen!.id) }
        tap(.open)
        tap(.open)
        try await waitUntil { browser.screen?.actions.contains(.next) == true }
        let first = try XCTUnwrap(browser.screen)
        XCTAssertEqual(first.title, "Open on Mac · 1/2")
        XCTAssertEqual(first.subtitle, "Read only while open")
        XCTAssertEqual(first.actions, [.next, .back])
        tap(.next)
        let last = try XCTUnwrap(browser.screen)
        XCTAssertEqual(last.title, "Open on Mac · 2/2")
        XCTAssertEqual(last.subtitle, first.subtitle)
        XCTAssertEqual(first.body + last.body, answer)
        XCTAssertEqual(last.actions, [.previous, .back])
        tap(.reply)
        XCTAssertEqual(browser.screen?.id, last.id)
        XCTAssertEqual(io.dictations, 0)
        tap(.back)
        tap(.next)
        tap(.open)
        try await waitUntil { browser.screen?.body == "Available" }
        XCTAssertEqual(browser.screen?.title, "Saved answer · 1/1")
        XCTAssertEqual(browser.screen?.subtitle, "2 · Second")
        XCTAssertTrue(browser.screen?.actions.contains(.reply) == true)
    }

    func testOpenOnMacWithoutAnOfferStillExplainsReadOnlyMode() async throws {
        let browser = ThreadBrowser()
        let voice = ThreadVoice(speech: Speech(io: SilentSpeechIO()), open: { id in
            let json = #"{"id":"\#(id)","answer":"Saved answer","writerActive":true}"#
            return try JSONDecoder().decode(ThreadDetail.self, from: Data(json.utf8))
        }, send: { _, _, _ in XCTFail("Unexpected send"); return "" })
        browser.start(rows, voice: voice) { _ in nil }
        defer { browser.stop() }
        for _ in 0..<2 { browser.tap(.open, on: browser.screen!.id) }
        try await waitUntil { browser.screen?.body == "Saved answer" }
        XCTAssertEqual(browser.screen?.title, "Open on Mac · 1/1")
        XCTAssertEqual(browser.screen?.subtitle, "Read only while open")
        XCTAssertEqual(browser.screen?.actions, [.back])
    }

    func testOldAnswerStopsBeforeMicOrSendAndRequiresReopening() async throws {
        let io = SilentSpeechIO()
        io.privateOutputs = nil
        io.otherOutputs = [(.bluetoothHFP, "test")]
        io.handsFreeInput = true
        let speech = Speech(io: io)
        var instant = ContinuousClock.now
        let browser = ThreadBrowser(now: { instant })
        var sends = 0
        let voice = ThreadVoice(speech: speech, open: {
            ThreadDetail(id: $0, answer: "Answer", ticket: UUID())
        }, send: { _, _, _ in sends += 1; return "Delivered" })
        browser.start(rows, voice: voice) { _ in nil }
        defer { browser.stop() }
        func tap(_ action: ThreadAction) { browser.tap(action, on: browser.screen!.id) }
        tap(.open)
        tap(.open)
        try await waitUntil { browser.screen?.actions.contains(.reply) == true }
        instant = instant.advanced(by: .seconds(181))
        tap(.reply)
        XCTAssertEqual(browser.screen?.title, "Reply expired")
        XCTAssertEqual(browser.screen?.actions, [.back])
        guard browser.screen?.actions == [.back] else { return }
        XCTAssertEqual(io.dictations, 0)
        tap(.back)
        tap(.open)
        try await waitUntil { browser.screen?.actions.contains(.reply) == true }
        instant = instant.advanced(by: .seconds(165))
        tap(.reply)
        try await waitUntil { speech.listening }
        io.receive?("Private draft", true, false)
        XCTAssertTrue(browser.screen!.actions.contains(.send))
        instant = instant.advanced(by: .seconds(16))
        tap(.send)
        XCTAssertEqual(browser.screen?.title, "Reply expired")
        XCTAssertFalse(browser.screen!.body.contains("Private draft"))
        XCTAssertEqual(browser.screen?.actions, [.back])
        XCTAssertEqual(sends, 0)
    }

    func testOnlyVerifiedRejectionsSayNothingSent() async throws {
        let cases: [(Error, String)] = [
            (VoiceReplyError.expired, "Reply expired"),
            (VoiceReplyError.changed, "Thread changed"),
            (VoiceReplyError.writerActive, "Thread in use"),
            (VoiceReplyError.unavailable, "Mac unavailable"),
            (VoiceReplyError.failed, "Mac reply failed"),
            (VoiceReplyError.unverified, "Reply unverified"),
            (URLError(.timedOut), "Reply unverified")
        ]
        for (error, expected) in cases {
            let io = SilentSpeechIO()
            io.privateOutputs = nil
            io.otherOutputs = [(.bluetoothHFP, "test")]
            io.handsFreeInput = true
            let speech = Speech(io: io)
            let browser = ThreadBrowser()
            var sends = 0
            let voice = ThreadVoice(speech: speech, open: {
                ThreadDetail(id: $0, answer: "Answer", ticket: UUID())
            }, send: { _, _, _ in sends += 1; throw error })
            browser.start(rows, voice: voice) { _ in nil }
            defer { browser.stop() }
            func tap(_ action: ThreadAction) { browser.tap(action, on: browser.screen!.id) }
            tap(.open)
            tap(.open)
            try await waitUntil { browser.screen?.actions.contains(.reply) == true }
            tap(.reply)
            try await waitUntil { speech.listening }
            io.receive?("Private draft", true, false)
            tap(.send)
            try await waitUntil { sends == 1 && browser.screen?.title != "Sending reply" }
            let screen = try XCTUnwrap(browser.screen)
            XCTAssertEqual(screen.title, expected)
            XCTAssertEqual(screen.subtitle, "1 · First")
            let unsent = ["Reply expired", "Thread changed", "Thread in use", "Mac unavailable"].contains(expected)
            if expected == "Thread in use" {
                XCTAssertEqual(screen.body, "Nothing sent. Try another thread or close it on the Mac.")
            }
            XCTAssertEqual(screen.body.hasPrefix("Nothing sent."), unsent)
            if !unsent { XCTAssertTrue(screen.body.contains("Mac")) }
            XCTAssertFalse(screen.body.contains("Private draft"))
            XCTAssertEqual(screen.actions, [.back])
            tap(.send)
            XCTAssertEqual(sends, 1)
            tap(.back)
            XCTAssertEqual(browser.screen?.body, "First")
            XCTAssertNotEqual(browser.screen?.subtitle, screen.subtitle)
        }
    }

    func testVoiceReviewAndSendOnce() async throws {
        let io = SilentSpeechIO()
        io.privateOutputs = nil
        io.otherOutputs = [(.bluetoothHFP, "test")]
        io.handsFreeInput = true
        let speech = Speech(io: io)
        let browser = ThreadBrowser()
        let ticket = UUID()
        var sent = [String]()
        let voice = ThreadVoice(speech: speech, open: { ThreadDetail(id: $0, answer: "First answer", ticket: ticket) },
                                send: { [rows] id, key, text in
            XCTAssertEqual(id, rows[1].id)
            XCTAssertEqual(ticket, key)
            sent.append(text)
            return "New answer"
        })
        browser.start(rows, voice: voice) { _ in XCTFail(); return nil }
        func tap(_ action: ThreadAction) { browser.tap(action, on: browser.screen!.id) }
        tap(.open)
        tap(.next)
        tap(.open)
        try await waitUntil { browser.screen?.actions.contains(.reply) == true }
        tap(.reply)
        try await waitUntil { speech.listening }
        io.receive?("  Private words  ", false, false)
        tap(.review)
        XCTAssertFalse(io.active)
        XCTAssertEqual(browser.screen?.body, "Private words")
        XCTAssertNotEqual(browser.screen?.primary, .send)
        let abandoned = browser.screen!.id
        tap(.cancel)
        XCTAssertEqual(browser.screen?.title, "Saved answer · 1/1")
        XCTAssertEqual(browser.screen?.subtitle, "2 · Second")
        browser.tap(.send, on: abandoned)
        XCTAssertTrue(sent.isEmpty)
        tap(.reply)
        try await waitUntil { speech.listening }
        io.receive?("Repeat the label", true, false)
        let reviewed = browser.screen!.id
        XCTAssertTrue(sent.isEmpty)
        tap(.send)
        XCTAssertEqual(browser.screen?.title, "Sending reply")
        XCTAssertEqual(browser.screen?.subtitle, "2 · Second")
        browser.tap(.send, on: reviewed)
        try await waitUntil { browser.screen?.body == "New answer" }
        XCTAssertEqual(browser.screen?.title, "New reply · 1/1")
        XCTAssertEqual(browser.screen?.subtitle, "2 · Second")
        XCTAssertEqual(sent, ["Repeat the label"])
        XCTAssertFalse(browser.screen!.actions.contains(.reply))
        browser.stop()
    }

    func testVoiceTargetStaysOnEverySavedAndNewPage() async throws {
        let io = SilentSpeechIO()
        io.privateOutputs = nil
        io.otherOutputs = [(.bluetoothHFP, "test")]
        io.handsFreeInput = true
        let browser = ThreadBrowser()
        let title = "Garden travel plan " + String(repeating: "🌳", count: 32)
        let second = SavedThread(id: UUID(), title: title, project: "Demo", updatedAt: 42)
        let text = String(repeating: "A", count: 86) + "end"
        let voice = ThreadVoice(speech: Speech(io: io), open: { id in
            ThreadDetail(id: id, answer: text, ticket: UUID())
        }, send: { id, _, _ in
            XCTAssertEqual(id, second.id)
            // Identical text should still be labeled by its source.
            return text
        })
        browser.start([rows[0], second], voice: voice) { _ in nil }
        defer { browser.stop() }
        func tap(_ action: ThreadAction) { browser.tap(action, on: browser.screen!.id) }
        tap(.open)
        tap(.next)
        XCTAssertEqual(browser.screen?.body, title)
        tap(.open)
        try await waitUntil { browser.screen?.actions.contains(.reply) == true }
        let cue = try XCTUnwrap(browser.screen?.subtitle)
        XCTAssertTrue(cue.hasPrefix("2 · Garden travel"))
        XCTAssertTrue(cue.hasSuffix("…"))
        XCTAssertEqual(LensCard(title: cue, text: "").title, cue)
        func checkPages(_ heading: String) {
            let first = browser.screen!
            XCTAssertEqual(first.title, "\(heading) · 1/2")
            XCTAssertEqual(first.subtitle, cue)
            tap(.next)
            XCTAssertEqual(browser.screen?.title, "\(heading) · 2/2")
            XCTAssertEqual(browser.screen?.subtitle, cue)
            XCTAssertEqual(first.body + browser.screen!.body, text)
        }
        checkPages("Saved answer")
        tap(.reply)
        try await waitUntil { voice.speech.listening }
        io.receive?("Short question", true, false)
        XCTAssertEqual(browser.screen?.title, "Review reply")
        XCTAssertEqual(browser.screen?.subtitle, cue)
        tap(.send)
        XCTAssertEqual(browser.screen?.title, "Sending reply")
        XCTAssertEqual(browser.screen?.subtitle, cue)
        try await waitUntil { browser.screen?.actions.contains(.next) == true }
        checkPages("New reply")
        tap(.back)
        XCTAssertEqual(browser.screen?.body, title)
        XCTAssertNotEqual(browser.screen?.subtitle, cue)
        tap(.previous)
        tap(.open)
        try await waitUntil { browser.screen?.actions.contains(.reply) == true }
        XCTAssertEqual(browser.screen?.title, "Saved answer · 1/2")
        XCTAssertEqual(browser.screen?.subtitle, "1 · First")
        browser.stop()
        XCTAssertNil(browser.screen)
    }

    func testLateVoiceResultCannotReplaceAnotherRowsSavedAnswer() async throws {
        let io = SilentSpeechIO()
        io.privateOutputs = nil
        io.otherOutputs = [(.bluetoothHFP, "test")]
        io.handsFreeInput = true
        let browser = ThreadBrowser()
        var complete: CheckedContinuation<String, Never>?
        var sends = 0
        let voice = ThreadVoice(speech: Speech(io: io), open: {
            ThreadDetail(id: $0, answer: "Saved", ticket: UUID())
        }, send: { _, _, _ in
            sends += 1
            return await withCheckedContinuation { complete = $0 }
        })
        browser.start(rows, voice: voice) { _ in nil }
        defer { browser.stop() }
        func tap(_ action: ThreadAction) { browser.tap(action, on: browser.screen!.id) }
        tap(.open)
        tap(.open)
        try await waitUntil { browser.screen?.actions.contains(.reply) == true }
        tap(.reply)
        try await waitUntil { voice.speech.listening }
        io.receive?("Question", true, false)
        let review = browser.screen!.id
        tap(.send)
        try await waitUntil { complete != nil }
        tap(.back)
        tap(.next)
        tap(.open)
        try await waitUntil { browser.screen?.body == "Saved" }
        let saved = browser.screen!.id
        complete?.resume(returning: "Late answer")
        await Task.yield()
        browser.tap(.send, on: review)
        XCTAssertEqual(sends, 1)
        XCTAssertEqual(browser.screen?.id, saved)
        XCTAssertEqual(browser.screen?.title, "Saved answer · 1/1")
        XCTAssertEqual(browser.screen?.subtitle, "2 · Second")
    }

    func testVoiceRejectsPhoneMicOversizeAndInterruptions() async throws {
        let io = SilentSpeechIO()
        io.privateOutputs = nil
        io.otherOutputs = [(.bluetoothHFP, "test")]
        let speech = Speech(io: io)
        let browser = ThreadBrowser()
        let voice = ThreadVoice(speech: speech, open: { ThreadDetail(id: $0, answer: "Answer", ticket: UUID()) },
                                send: { _, _, _ in XCTFail(); return "" })
        browser.start(rows, voice: voice) { _ in nil }
        func tap(_ action: ThreadAction) { browser.tap(action, on: browser.screen!.id) }
        tap(.open)
        tap(.open)
        try await waitUntil { browser.screen?.actions.contains(.reply) == true }
        tap(.reply)
        try await waitUntil { browser.screen?.actions.contains(.reply) == true }
        XCTAssertEqual(io.dictations, 0)
        io.handsFreeInput = true
        tap(.reply)
        try await waitUntil { speech.listening }
        io.receive?(String(repeating: "x", count: 120), true, false)
        XCTAssertFalse(browser.screen!.actions.contains(.send))
        tap(.reply)
        try await waitUntil { speech.listening }
        io.receive?("Secret", true, false)
        let review = browser.screen!.id
        speech.interrupted()
        browser.tap(.send, on: review)
        XCTAssertNotEqual(browser.screen?.body, "Secret")
        tap(.reply)
        try await waitUntil { speech.listening }
        let late = io.receive
        browser.stop()
        late?("Private", true, false)
        XCTAssertNil(browser.screen)
        XCTAssertFalse(io.active)
    }

    let rows = ["First", "Second"].map { SavedThread(id: UUID(), title: $0, project: "Demo", updatedAt: 25) }

    func testSeparateInvitation() async throws {
        let url = URL(string: "codexdisplay://threads?address=https%3A%2F%2F100.64.1.2%3A8788%23" + String(repeating: "a", count: 64))!
        XCTAssertNil(PairInvite(url))
        XCTAssertNotNil(PairInvite(url, threads: true))
        XCTAssertNil(PairInvite(URL(string: url.absoluteString + "&code=12345678")!, threads: true))
    }

    func testBoundedPagesWithWideText() {
        let text = String(repeating: "Hello 🌊 世界 ", count: 35)
        let pages = ThreadBrowser.chunks(text)
        XCTAssertEqual(pages.joined(), text)
        XCTAssertTrue(pages.allSatisfy { $0.count <= 86 })
    }

    func testNavigationAndOldScreenRejection() async throws {
        let browser = ThreadBrowser()
        browser.start(rows) { [rows] id in
            XCTAssertEqual(id, rows[1].id)
            return String(repeating: "answer ", count: 30)
        }
        let home = browser.screen!
        browser.tap(.open, on: home.id)
        browser.tap(.previous, on: browser.screen!.id)
        XCTAssertEqual(browser.screen?.body, "First")
        browser.tap(.next, on: browser.screen!.id)
        XCTAssertEqual(browser.screen?.body, "Second")
        browser.tap(.close, on: home.id)
        browser.tap(.open, on: browser.screen!.id)
        try await waitUntil { browser.screen?.body.hasPrefix("answer") == true }
        XCTAssertTrue(browser.screen?.title.hasPrefix("Latest answer") == true)
        XCTAssertNil(browser.screen?.subtitle)
        let firstPage = browser.screen!.id
        browser.tap(.next, on: firstPage)
        XCTAssertNotEqual(browser.screen?.id, firstPage)
        browser.tap(.back, on: browser.screen!.id)
        XCTAssertEqual(browser.screen?.body, "Second")
        browser.stop()
        XCTAssertNil(browser.screen)
    }

    func testLateAnswerAfterExitIsDiscarded() async throws {
        let browser = ThreadBrowser()
        var complete: CheckedContinuation<String?, Never>?
        browser.start(rows) { _ in await withCheckedContinuation { complete = $0 } }
        for _ in 0..<2 { browser.tap(.open, on: browser.screen!.id) }
        try await waitUntil { complete != nil }
        browser.stop()
        complete?.resume(returning: "Private answer")
        await Task.yield()
        XCTAssertNil(browser.screen)
    }

    #if targetEnvironment(simulator)
    func testMockBandDictatesReviewsAndConfirmsOnlyWithRightSwipe() async throws {
        let glasses = GlassesController()
        await glasses.enableMock()
        addTeardownBlock { @MainActor in await glasses.removeMock() }
        let browser = ThreadBrowser()
        let io = SilentSpeechIO()
        io.privateOutputs = nil
        io.otherOutputs = [(.bluetoothHFP, "test")]
        io.handsFreeInput = true
        var sent = [String]()
        let voice = ThreadVoice(speech: Speech(io: io), open: {
            ThreadDetail(id: $0, answer: "Ready", ticket: UUID())
        }, send: { _, _, text in
            sent.append(text)
            return "Result"
        })
        browser.start(rows, glasses: glasses, voice: voice) { _ in nil }
        func waitFor(_ body: String) async throws {
            try await waitUntil { browser.screen?.body == body && !browser.drawing }
        }
        try await waitUntil { glasses.bandActive && !browser.drawing }
        glasses.mockBand(.open)
        try await waitFor("First")
        glasses.mockBand(.open)
        try await waitFor("Ready")
        glasses.mockBand(.reply)
        try await waitUntil { voice.speech.listening && !browser.drawing }
        io.receive?("Read this", false, false)
        glasses.mockBand(.review)
        try await waitFor("Read this")
        glasses.mockBand(.open)
        glasses.mockBand(.cancel)
        try await waitFor("Ready")
        XCTAssertTrue(sent.isEmpty)
        glasses.mockBand(.reply)
        try await waitUntil { voice.speech.listening && !browser.drawing }
        io.receive?("Confirmed", true, false)
        try await waitFor("Confirmed")
        glasses.mockBand(.send)
        try await waitFor("Result")
        XCTAssertEqual(sent, ["Confirmed"])
        browser.stop()
    }

    func testNativeButtonsAndBackground() async throws {
        let studio = Studio()
        let glasses = studio.glasses
        await glasses.enableMock()
        addTeardownBlock { @MainActor in await glasses.removeMock() }
        let browser = ThreadBrowser()
        browser.start(rows, glasses: glasses, band: false) { _ in "Completed" }
        try await waitUntil { glasses.cardsDelivered == 1 && !browser.drawing }
        XCTAssertFalse(glasses.bandActive)
        browser.tap(.open, on: browser.screen!.id)
        try await waitUntil { glasses.cardsDelivered == 2 && !browser.drawing }
        XCTAssertEqual(browser.screen?.body, "First")
        studio.goPrivate()
        XCTAssertNil(browser.screen)
        XCTAssertFalse(glasses.lensInUse)
    }

    func testMockBandAndDisconnect() async throws {
        let glasses = GlassesController()
        await glasses.enableMock()
        addTeardownBlock { @MainActor in await glasses.removeMock() }
        let browser = ThreadBrowser()
        browser.start(rows, glasses: glasses) { _ in "Completed" }
        try await waitUntil { glasses.bandActive && glasses.cardsDelivered == 1 }
        glasses.mockBand(.open)
        try await waitUntil { glasses.cardsDelivered == 2 }
        glasses.mockBand(.next)
        try await waitUntil { glasses.cardsDelivered == 3 }
        XCTAssertEqual(browser.screen?.body,"Second")
        glasses.mockBand(.open)
        try await waitUntil { browser.screen?.body == "Completed" && !browser.drawing }
        glasses.mockBand(.back)
        try await waitUntil { browser.screen?.body == "Second" }
        glasses.mockPower(false)
        try await waitUntil { browser.screen == nil && !glasses.bandActive }
        XCTAssertFalse(glasses.streaming)
    }
    #endif
}
#endif
