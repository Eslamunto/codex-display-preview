import Combine
import Foundation

struct SavedThread: Decodable, Identifiable {
    let id: UUID
    let title, project: String
    let updatedAt: Int
}

struct ThreadDetail: Decodable {
    let id: UUID
    let answer: String?
    let ticket: UUID?
    var writerActive: Bool?
}

@MainActor
struct ThreadVoice {
    let speech: Speech
    let open: (UUID) async throws -> ThreadDetail
    let send: (UUID, UUID, String) async throws -> String
}

enum ThreadAction: String, Sendable {
    case reply = "Reply", review = "Review", cancel = "Cancel", send = "Send"
    case open = "Open", previous = "Prev", next = "Next", back = "Back", close = "Close"
}

struct ThreadScreen: Identifiable, Sendable {
    let id = UUID()
    let title, body: String
    let subtitle: String?
    let actions: [ThreadAction]
    var primary: ThreadAction {
        if actions.contains(.review) { return .review }
        if actions.contains(.cancel) { return .cancel }
        if actions.contains(.reply) { return .reply }
        if actions.contains(.open) { return .open }
        if actions.contains(.next) { return .next }
        return actions.contains(.close) ? .close : .back
    }
}

@MainActor
final class ThreadBrowser: ObservableObject {
    @Published private(set) var screen: ThreadScreen?
    @Published private(set) var drawing = false
    @Published private(set) var failure: String?
    private var list = [SavedThread]()
    private var index = 0
    private var pages = [String]()
    private var page = 0
    private enum Position { case home, list, loading, answer, listening, review }
    private var voice: ThreadVoice?
    private struct ReplyOffer {
        let ticket: UUID
        let deadline: ContinuousClock.Instant
    }
    private var offer: ReplyOffer?
    private enum AnswerSource: String {
        case saved = "Saved answer"
        case received = "New reply"
        case busy = "Open on Mac"
    }
    private var answerSource = AnswerSource.saved
    private var draft = ""
    private var reviewedRevision: UInt64?
    private var position = Position.home
    private var read: ((UUID) async throws -> String?)?
    private var loading: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private weak var glasses: GlassesController?
    private let now: () -> ContinuousClock.Instant

    init(now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.now = now
    }

    func start(_ rows: [SavedThread], glasses: GlassesController? = nil, band: Bool = true,
               check: (() async throws -> Void)? = nil, voice: ThreadVoice? = nil,
               read: @escaping (UUID) async throws -> String?) {
        stop()
        failure = nil
        self.glasses = glasses
        self.voice = voice
        self.read = read
        list = rows
        index = 0
        glasses?.beginBrowsing(band: band) { [weak self] in self?.stop("Glasses disconnected. Start again.") }
        if let check {
            monitor = Task { [weak self] in
                do {
                    while !Task.isCancelled {
                        try await Task.sleep(for: .seconds(5))
                        try await check()
                    }
                } catch {
                    if !Task.isCancelled { self?.stop("Threads disconnected. Check the Mac and pairing.") }
                }
            }
        }
        home()
    }

    func stop(_ reason: String? = nil) {
        clearDraft()
        voice = nil
        offer = nil
        answerSource = .saved
        monitor?.cancel()
        monitor = nil
        screen = nil
        read = nil
        list = []
        pages = []
        drawing = false
        failure = reason
        glasses?.endBrowsing()
        glasses = nil
    }

    private func show(_ position: Position, _ title: String, _ body: String, _ actions: [ThreadAction], subtitle: String? = nil) {
        self.position = position
        let next = ThreadScreen(title: title, body: body, subtitle: subtitle ?? target(for: position), actions: actions)
        screen = next
        guard let glasses else { return }
        drawing = true
        Task { [weak self] in
            guard self?.screen?.id == next.id else { return }
            let ok = await glasses.showThread(next) { [weak self] action in
                self?.tap(action, on: next.id)
            }
            guard let self, self.screen?.id == next.id else { return }
            self.drawing = false
            if !ok { self.stop("Lens unavailable. Reconnect your glasses and retry.") }
        }
    }

    private func home() {
        show(.home, "Mac threads", list.isEmpty ? "No recent threads for these projects." :
                "\(list.count) recent · " + (voice == nil ? "Read only" : "Voice replies"), list.isEmpty ? [.close] : [.open, .close])
    }

    private func summary() {
        let row = list[index]
        let when = Date(timeIntervalSince1970: Double(row.updatedAt)).formatted(date: .numeric, time: .shortened)
        let label = "\(index + 1)/\(list.count) · \(row.project.prefix(16))"
        show(.list, label, row.title,
             (index > 0 ? [.previous] : []) + [.open] + (index + 1 < list.count ? [.next] : []) + [.back], subtitle: when)
    }

    // Keep the selected row visible without using space reserved for the answer.
    // Leave room for a two-digit row number and the truncation mark on the lens.
    private func target(for position: Position) -> String? {
        guard voice != nil, position != .home, position != .list, list.indices.contains(index) else { return nil }
        let parts = Self.chunks(list[index].title, limit: 18)
        let name = parts[0].trimmingCharacters(in: .whitespacesAndNewlines) + (parts.count > 1 ? "…" : "")
        return LensCard(title: "\(index + 1) · \(name)", text: "").title
    }

    private func answer() {
        var actions: [ThreadAction] = offer == nil ? [] : [.reply]
        if page > 0 { actions.append(.previous) }
        if page + 1 < pages.count { actions.append(.next) }
        let heading = voice == nil ? "Latest answer" : answerSource.rawValue
        show(.answer, "\(heading) · \(page + 1)/\(pages.count)", pages[page], actions + [.back],
             subtitle: answerSource == .busy ? "Read only while open" : nil)
    }

    private func clearDraft() {
        loading?.cancel()
        loading = nil
        draft = ""
        reviewedRevision = nil
        guard let speech = voice?.speech else { return }
        speech.onError = nil
        speech.onRouteChange = nil
        speech.onWords = nil
        speech.onFinal = nil
        speech.stop()
    }

    private func retry(_ message: String) {
        clearDraft()
        show(.answer, "Nothing sent", message, [.reply, .back])
    }

    private func replyFailure(_ error: VoiceReplyError) {
        let message: (String, String)
        switch error {
        case .expired:
            message = ("Reply expired", "Nothing sent. Go back and reopen the answer.")
        case .changed:
            message = ("Thread changed", "Nothing sent. Open the latest answer when the thread is idle.")
        case .writerActive:
            message = ("Thread in use", "Nothing sent. Try another thread or close it on the Mac.")
        case .unavailable:
            message = ("Mac unavailable", "Nothing sent. Check Codex on the Mac, then reopen the answer.")
        case .failed:
            message = ("Mac reply failed", "Delivery uncertain. Check Mac history before sending again.")
        case .unverified:
            message = ("Reply unverified", "Check this thread on your Mac before trying again.")
        }
        show(.loading, message.0, message.1, [.back])
    }

    private func currentTicket() -> UUID? {
        guard let offer else { return nil }
        guard now() < offer.deadline else {
            self.offer = nil
            clearDraft()
            replyFailure(.expired)
            return nil
        }
        return offer.ticket
    }

    private func dictate() {
        guard let speech = voice?.speech, currentTicket() != nil else { return }
        clearDraft()
        show(.listening, "Getting mic ready", "Wait for Listening…", [.cancel])
        speech.onError = { [weak self] error in self?.retry(error) }
        speech.onRouteChange = { [weak self] interrupted in
            if interrupted { self?.retry("Audio interrupted. Check your glasses and retry.") }
        }
        speech.onWords = { [weak self] words in self?.draft = words }
        speech.onFinal = { [weak self] in self?.review() }
        loading = Task { [weak self] in
            guard !Task.isCancelled else { return }
            await speech.dictate(headphones: true, requireHandsFree: true)
            guard !Task.isCancelled, speech.listening, self?.position == .listening else { return }
            self?.show(.listening, "Listening", "Say a short reply, then select Review.", [.review, .cancel])
        }
    }

    private func review() {
        guard position == .listening, let speech = voice?.speech, currentTicket() != nil else { return }
        reviewedRevision = speech.interruptionRevision
        guard speech.handsFreeCapture else {
            return retry("Check your Bluetooth microphone and retry.")
        }
        speech.stop()
        draft = draft.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !draft.isEmpty else { return retry("No words detected. Try again.") }
        guard Self.chunks(draft) == [draft], draft.utf16.count <= 600,
              LensCard(title: "", text: draft).body == draft else {
            return retry("Reply must fit on one card. Try a shorter message.")
        }
        show(.review, "Review reply", draft, [.cancel, .send])
        loading = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(45)) } catch { return }
            self?.retry("Review expired. Dictate again.")
        }
    }

    private func send() {
        guard position == .review, let voice, let ticket = currentTicket() else { return }
        guard reviewedRevision == voice.speech.interruptionRevision else {
            return retry("Audio interrupted. Dictate again.")
        }
        let text = draft
        let selected = list[index].id
        offer = nil
        clearDraft()
        show(.loading, "Sending reply", "Waiting for Codex…", [.back])
        let request = screen?.id
        loading = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let answer = try await voice.send(selected, ticket, text)
                guard let self, self.screen?.id == request, !Task.isCancelled else { return }
                self.answerSource = .received
                self.pages = Self.chunks(answer)
                self.page = 0
                self.answer()
            } catch {
                guard self?.screen?.id == request, !Task.isCancelled else { return }
                self?.replyFailure(error as? VoiceReplyError ?? .unverified)
            }
        }
    }

    func tap(_ action: ThreadAction, on id: UUID) {
        guard let screen, screen.id == id, !drawing, screen.actions.contains(action) else { return }
        switch action {
        case .reply: dictate()
        case .review: review()
        case .cancel:
            clearDraft()
            answer()
        case .send: send()
        case .close: stop()
        case .back:
            if position == .list { home() }
            else {
                clearDraft()
                offer = nil
                answerSource = .saved
                pages = []
                summary()
            }
        case .next, .previous:
            let step = action == .next ? 1 : -1
            if position == .list { index += step; summary() }
            else { page += step; answer() }
        case .open:
            if position == .home { summary(); return }
            guard let read else { return }
            let voice = self.voice
            let selected = list[index].id
            // The Mac issues a single-use ticket for three minutes. Start the
            // local window before the read so network delay cannot extend it.
            let deadline = now().advanced(by: .seconds(180))
            show(.loading, "Mac threads", "Reading latest answer…", [.back])
            let request = self.screen?.id
            loading = Task { [weak self] in
                do {
                    let detail: ThreadDetail
                    if let voice { detail = try await voice.open(selected) }
                    else { detail = ThreadDetail(id: selected, answer: try await read(selected), ticket: nil) }
                    guard detail.id == selected else { throw BridgeError.invalid }
                    guard let self, self.screen?.id == request, !Task.isCancelled else { return }
                    // A busy thread is always read-only, even with a conflicting ticket.
                    self.answerSource = detail.writerActive == true ? .busy : .saved
                    self.offer = self.answerSource == .busy || detail.answer == nil ? nil : detail.ticket.map {
                        ReplyOffer(ticket: $0, deadline: deadline)
                    }
                    self.pages = Self.chunks(detail.answer ?? "No final answer in the last three turns.")
                    self.page = 0
                    self.answer()
                } catch {
                    guard self?.screen?.id == request, !Task.isCancelled else { return }
                    self?.stop("Couldn’t read this thread. Refresh the list and check your connection.")
                }
            }
        }
    }

    // Bound wide text and keep whole graphemes across consecutive lens pages.
    static func chunks(_ text: String, limit: Int = 86) -> [String] {
        var pages = [String]()
        var line = ""
        var width = 0
        for ch in text {
            let size = ch.isASCII ? 1 : 2
            if width + size > limit {
                pages.append(line)
                line = ""
                width = 0
            }
            line.append(ch.utf8.count > 64 ? "�" : ch)
            width += size
        }
        if !line.isEmpty { pages.append(line) }
        return pages.isEmpty ? ["No answer available."] : pages
    }
}
