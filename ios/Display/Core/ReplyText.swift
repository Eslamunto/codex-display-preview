import Foundation

/// Use inline emphasis in an answer. Never give model output a tappable
/// destination or hide URLs, code blocks, or literal HTML inside a reply.
/// The file review always uses the original proposal independently of this view.
struct ReplyText {
    let formatted: AttributedString
    var spoken: String { String(formatted.characters) }

    init(_ source: String) {
        guard source.contains("**") || source.contains("`"),
            !source.contains("```"),
            source.rangeOfCharacter(from: CharacterSet(charactersIn: "<>[]\\&~")) == nil,
            let parsed = try? AttributedString(
                markdown: source,
                options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .throwError)),
            parsed.runs.allSatisfy({ $0.link == nil })
        else {
            formatted = AttributedString(source)
            return
        }
        formatted = parsed
    }
}
