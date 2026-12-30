import Foundation

/// Test-only, literal observations. Keep values in memory and report only set sizes.
struct DiagnosticMatches {
    private(set) var isolated = Set<Data>()
    private(set) var fields = Set<Data>()
    private(set) var uuidFields = Set<Int>()

    // Consume complete scalars, including quoted messages, in one pass. The
    // final alternative skips stray strings, stopping at the line end if unclosed.
    // No private values enter the pattern, and escapes are never decoded.
    private static let tokens: NSRegularExpression = {
        let key = #"device[_ ]?(?:id|identifier)"#
        // Capture 1 is any label. Only a recognized device label fills 2.
        let label = #"(?:(("\#(key)"|'\#(key)'|\#(key))|[a-z_][\w.-]*|"[^"\\\r\n]*"|'[^'\\\r\n]*')[ \t]*[:=][ \t]*)?"#
        // Captures 3–5 are openings. Validate their closing sequence in 9.
        let wrapper = #"(Optional\([ \t]*)?((?:deviceId|deviceIdentifier|UUID)\([ \t]*(?:rawValue:[ \t]*)?)?([<\[({]?)"#
        // Captures 6–8 hold one literal scalar. Internal brackets in an
        // opaque token such as unit[4] belong to that token.
        let quoted = #""((?:[^"\\\r\n]++|\\[^\r\n])*+)"|'((?:[^'\\\r\n]++|\\[^\r\n])*+)'"#
        let atom = #"[^\s,;'"<>(){}\[\]]"#
        let bare = #"(\#(atom)++(?:\[\#(atom)*+\]\#(atom)*+)*+)"#
        let skip = #""(?:[^"\\\r\n]++|\\[^\r\n])*+"?|'(?:[^'\\\r\n]++|\\[^\r\n])*+'?"#
        let pattern = #"(?<![^\s,;{(\[])"# + label + wrapper + "(?:" + quoted + "|" + bare + ")"
            + #"([>\])}]*)(?=$|[\s,;])|"# + skip
        return try! NSRegularExpression(pattern: pattern, options: .caseInsensitive)
    }()

    static func scan(text: String, candidates: Set<Data>) -> Self {
        var result = Self()
        let source = text as NSString
        let pairs = ["<": ">", "[": "]", "(": ")", "{": "}", "": ""]
        tokens.enumerateMatches(in: text, range: NSRange(location: 0, length: source.length)) { match, _, _ in
            guard let match else { return }
            func has(_ index: Int) -> Bool { match.range(at: index).location != NSNotFound }
            guard let index = (6...8).first(where: has) else { return }
            let span = match.range(at: index)
            let direct = has(2)
            guard direct || !candidates.isEmpty, span.length > 0 else { return }
            let bracket = source.substring(with: match.range(at: 5))
            let closing = source.substring(with: match.range(at: 9))
            let required = (pairs[bracket] ?? "") + (has(4) ? ")" : "") + (has(3) ? ")" : "")
            guard closing.hasPrefix(required),
                  closing.dropFirst(required.count).allSatisfy({ $0 == "}" || $0 == "]" }) else { return }

            let value = source.substring(with: span)
            if direct, span.length == 36, UUID(uuidString: value) != nil {
                result.uuidFields.insert(span.location)
            }
            guard !candidates.isEmpty else { return }
            let bytes = Data(value.utf8)
            guard candidates.contains(bytes),
                  !["nil", "null", "none", "redacted"].contains(value.lowercased()) else { return }
            result.isolated.insert(bytes)
            if direct { result.fields.insert(bytes) }
        }
        return result
    }
}
