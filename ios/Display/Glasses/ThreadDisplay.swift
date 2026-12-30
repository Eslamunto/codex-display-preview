import Foundation
import MWDATDisplay
import MWDATInputs

extension ThreadScreen {
    // Direct band events and native focus must never both handle the same selection.
    func view(band: Bool, click: @escaping @Sendable (ThreadAction) -> Void) -> FlexBox {
        let card = LensCard(title: title, text: body)
        return FlexBox(direction: .column, spacing: 10) {
            MWDATDisplay.Text(card.title, style: .heading)
            if let subtitle {
                MWDATDisplay.Text(subtitle, style: .body, color: .secondary)
            }
            MWDATDisplay.Text(card.body, style: .body)
            if band {
                MWDATDisplay.Text(actions.map { action in
                    switch action {
                    case .reply: return "Pinch Reply"
                    case .review: return "Pinch Review"
                    case .cancel: return "← Cancel"
                    case .send: return "→ Send"
                    case .open: return "Select"
                    case .next: return "↓ Next"
                    case .previous: return "↑ Prev"
                    case .back: return "← Back"
                    case .close: return "← Close"
                    }
                }.joined(separator: "   "), style: .body, color: .secondary)
            } else {
                ButtonGroup {
                    for action in actions {
                        if action == primary {
                            MWDATDisplay.Button(label: action.rawValue, onClick: { click(action) }).actionRole(.primary)
                        } else {
                            MWDATDisplay.Button(label: action.rawValue, style: .secondary, onClick: { click(action) })
                        }
                    }
                }
            }
        }.padding(18).background(.card)
    }

    func action(for event: InputEvent) -> ThreadAction? {
        guard event.source == .neuralBand else { return nil }
        switch event {
        case .nav(.up, _, _): return .previous
        case .nav(.down, _, _): return .next
        case .nav(.left, _, _), .back:
            if actions.contains(.cancel) { return .cancel }
            return actions.contains(.close) ? .close : .back
        case .nav(.right, _, _):
            if actions.contains(.send) { return .send }
            return actions.contains(.reply) || actions.contains(.cancel) ? nil : primary
        case .select: return primary == .cancel ? nil : primary
        default: return nil
        }
    }
}
