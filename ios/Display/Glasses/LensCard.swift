import Foundation

/// Keep only the compact preview while waiting for DAT. The original answer
/// stays on the phone. Width is a conservative estimate, not a lens measurement.
struct LensCard {
    let title: String
    let body: String

    init(title: String, text: String) {
        self.title = Self.preview(title, limit: 26, suffix: "…", fallback: "Codex Display")
        body = Self.preview(text, limit: 115, suffix: "… More on iPhone", fallback: "Read the full reply on iPhone.")
    }

    private static func preview(_ text: String, limit: Int, suffix: String, fallback: String) -> String {
        var line = ""
        var space = false
        var width = 0
        var boundary = ""
        for glyph in text {
            // A single extended grapheme can contain thousands of scalars.
            guard glyph.utf8.count <= 64 else { return fallback }
            if glyph.isWhitespace || glyph.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) {
                space = !line.isEmpty
                continue
            }
            if glyph.unicodeScalars.contains(where: { $0.properties.isBidiControl }) { continue }
            let wide = glyph.unicodeScalars.contains {
                $0.properties.isEmojiPresentation || (0x2E80...0xA4CF).contains($0.value)
                    || (0xAC00...0xD7A3).contains($0.value) || (0xFF01...0xFF60).contains($0.value)
                    || (0x20000...0x3FFFF).contains($0.value)
            }
            // Prefer complete words in spaced text. CJK and emoji can wrap
            // between glyphs. Don't present a clipped code as an answer.
            if (space || wide) && width + suffix.count <= limit { boundary = line }
            width += (space ? 1 : 0) + (wide ? 2 : 1)
            if width > limit { return boundary.isEmpty ? fallback : boundary + suffix }
            if space { line.append(" ") }
            space = false
            line.append(glyph)
        }
        return line.isEmpty ? fallback : line
    }
}
