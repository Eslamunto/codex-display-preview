#if DEBUG && targetEnvironment(simulator)
    import CoreImage
    import CoreMedia
    import CoreVideo
    import UIKit
    import XCTest
    @testable import CodexDisplay

    /// Each step leaves the selected frame in Studio for optional bridge review.
    /// The caller owns the DAT mock so the same pair can stay connected throughout.
    @MainActor
    final class CameraSwitchJourney {
        let studio: Studio
        private let phone = SyntheticPhoneInput()
        private var latePhone: (@MainActor () -> Void)?
        private var lateGlasses: ((CameraFrame) -> Void)?

        init(desk: TaskDesk? = nil) {
            studio = Studio(desk: desk, speech: Speech(io: SilentSpeechIO()), phone: phone)
        }

        @discardableResult
        func capture(_ source: LensSource) async throws -> String {
            let finder = studio.finder
            let glasses = studio.glasses
            studio.selectCamera(source)
            XCTAssertEqual(finder.source, source)
            XCTAssertFalse(finder.active || finder.sharing || glasses.cameraInUse)
            XCTAssertNil(finder.snapshot)
            XCTAssertNil(finder.origin)
            XCTAssertNil(finder.image)
            XCTAssertNil(studio.onDeviceText, "The previous card's text survived the switch.")

            await finder.start()
            // Simulate deliveries already queued when the old phone capture stopped.
            let before = finder.image
            latePhone?()
            XCTAssertTrue(finder.image === before)
            XCTAssertNil(finder.problem)
            XCTAssertTrue(finder.active)
            switch source {
            case .phone:
                let pixels = try phoneCard()
                lateGlasses?(CameraFrame(pixels: pixels, hostTime: CMClock.hostTimeClock.time))
                XCTAssertNil(finder.image, "A previous stream supplied the first phone preview.")
                let frame = try XCTUnwrap(phone.frame)
                let report = try XCTUnwrap(phone.report)
                latePhone = {
                    frame(pixels)
                    report("Previous phone camera stopped")
                }
                frame(pixels)
            case .glasses:
                XCTAssertNil(phone.frame)
                lateGlasses = try XCTUnwrap(glasses.onFrame)
                try await waitUntil { finder.image != nil && glasses.streaming }
            }

            let preview = try XCTUnwrap(finder.image)
            XCTAssertFalse(finder.sharing || studio.live.videoEnabled)
            await finder.take().value
            let selected = try XCTUnwrap(finder.snapshot)
            XCTAssertTrue(selected === preview)
            XCTAssertEqual(finder.origin, source.rawValue)
            XCTAssertNil(finder.image)
            XCTAssertFalse(finder.active || finder.sharing || glasses.cameraInUse || glasses.streaming)

            await studio.readText()
            let words = try XCTUnwrap(studio.onDeviceText, "Offline text recognition returned no text.")
            checkCard(words, from: source)
            XCTAssertTrue(finder.snapshot === selected)
            XCTAssertFalse(studio.reading || studio.calling || finder.sharing)
            return words
        }

        func checkCard(_ text: String, from source: LensSource, file: StaticString = #filePath, line: UInt = #line) {
            let friday = ["CAMP 64", "Friday", "tea", "lantern", "sleeping bag"]
            let sunday = ["Sunday", "water", "map", "jacket"]
            let current = phone.starts == 1 ? "Orchid" : "Harbor"
            let previous = phone.starts == 1 ? "Harbor" : "Orchid"
            let expected = source == .phone ? friday + [current] : sunday
            let excluded = source == .phone ? sunday + [previous] : friday + [current, previous]
            let words = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            for term in expected {
                XCTAssertTrue(words.localizedCaseInsensitiveContains(term), "Missing \(term) on \(source.rawValue).", file: file, line: line)
            }
            for term in excluded {
                XCTAssertFalse(words.localizedCaseInsensitiveContains(term), "Unexpected \(term) on \(source.rawValue).", file: file, line: line)
            }
        }

        /// Card two from docs/test-cards.html with a different footer on return.
        private func phoneCard() throws -> CVPixelBuffer {
            let size = CGSize(width: 960, height: 710)
            let format = UIGraphicsImageRendererFormat()
            format.opaque = true
            format.scale = 1
            let card = UIGraphicsImageRenderer(size: size, format: format).image { context in
                UIColor.white.setFill()
                context.fill(CGRect(origin: .zero, size: size))
                let lines = ["CAMP 64", "Pack for Friday", "Buy tea", "Bring a lantern", "Pack a sleeping bag",
                             phone.starts == 1 ? "Orchid" : "Harbor"]
                for (index, line) in lines.enumerated() {
                    let position = CGPoint(x: 60, y: 40 + 110 * CGFloat(index))
                    (line as NSString).draw(at: position, withAttributes: [
                        .foregroundColor: UIColor.black, .font: UIFont.boldSystemFont(ofSize: 60),
                    ])
                }
            }
            var buffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(
                nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA, nil, &buffer)
            XCTAssertEqual(status, kCVReturnSuccess)
            let pixels = try XCTUnwrap(buffer)
            let image = try XCTUnwrap(CIImage(image: card))
            CIContext().render(image, to: pixels)
            return pixels
        }
    }

    final class CameraSwitchTests: XCTestCase {
        @MainActor
        func testRemovingFrameClearsOnlyTheLensCardFromThatFrame() async throws {
            let journey = CameraSwitchJourney()
            let studio = journey.studio
            let glasses = studio.glasses
            let previous = studio.lensEnabled
            addTeardownBlock { await glasses.removeMock() }
            defer {
                studio.goPrivate()
                studio.lensEnabled = previous
            }
            await glasses.enableMock()
            studio.lensEnabled = true
            try await journey.capture(.phone)
            try await waitUntil { glasses.displayActive && glasses.cardsDelivered > 0 }
            // Dismissing the phone sheet leaves the frame selected.
            studio.onDeviceText = nil
            studio.selectCamera(.glasses)
            XCTAssertFalse(glasses.displayActive, "The lens still displayed text from the phone.")

            let first = glasses.cardsDelivered
            try await journey.capture(.glasses)
            try await waitUntil { glasses.displayActive && glasses.cardsDelivered > first }
            let second = glasses.cardsDelivered
            studio.showCard("Display", "A separate caption")
            try await waitUntil { glasses.cardsDelivered > second }
            studio.finder.remove()
            XCTAssertNil(studio.onDeviceText)
            XCTAssertTrue(glasses.displayActive, "Removing an image dismissed a newer caption.")
        }

        @MainActor
        func testOfflineOCRUsesCurrentCardAcrossCameraRoundTrip() async throws {
            let journey = CameraSwitchJourney()
            let glasses = journey.studio.glasses
            addTeardownBlock { await glasses.removeMock() }
            defer { journey.studio.goPrivate() }
            await glasses.enableMock()
            XCTAssertTrue(glasses.connected, glasses.status)
            try await journey.capture(.phone)
            try await journey.capture(.glasses)
            try await journey.capture(.phone)
        }
    }
#endif
