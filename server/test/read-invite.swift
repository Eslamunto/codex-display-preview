import CoreGraphics
import Foundation
import Vision

// Decode the actual terminal rows, including the quiet zone, without a camera.
// Do not echo malformed input or include a URL in failure diagnostics.
var input = Data()
while let chunk = try? FileHandle.standardInput.read(upToCount: 4096), !chunk.isEmpty {
    input.append(chunk)
    guard input.count <= 16384 else { exit(1) }
}
guard let text = String(data: input, encoding: .utf8), text.last == "\n" else { exit(1) }
let rows = text.dropLast().split(separator: "\n", omittingEmptySubsequences: false)
let width = rows.first?.count ?? 0
guard (29...81).contains(width), width % 2 == 1, rows.count == (width + 1) / 2 else { exit(1) }

// Each glyph contains two modules, upper first. Enlarge with hard edges.
let blocks: [Character: Int] = [" ": 0, "▀": 1, "▄": 2, "█": 3]
let scale = 10
let side = width * scale
var pixels = Data(repeating: 255, count: side * side)
for (row, line) in rows.enumerated() {
    guard line.count == width else { exit(1) }
    for (x, glyph) in line.enumerated() {
        guard let bits = blocks[glyph] else { exit(1) }
        for half in 0...1 where bits & (1 << half) != 0 {
            let y = row * 2 + half
            guard (4..<width - 4).contains(x), (4..<width - 4).contains(y) else { exit(1) }
            for dy in 0..<scale {
                let start = (y * scale + dy) * side + x * scale
                pixels.resetBytes(in: start..<start + scale)
            }
        }
    }
}
guard let provider = CGDataProvider(data: pixels as CFData),
      let image = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 8,
                          bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(),
                          bitmapInfo: CGBitmapInfo(rawValue: 0), provider: provider, decode: nil,
                          shouldInterpolate: false, intent: .defaultIntent) else { exit(1) }
let request = VNDetectBarcodesRequest()
request.symbologies = [.qr]
do { try VNImageRequestHandler(cgImage: image).perform([request]) } catch { exit(1) }
guard let results = request.results, results.count == 1,
      let invite = results.first?.payloadStringValue, invite.utf8.count <= 160,
      let match = invite.wholeMatch(
          of: #/codex(?:display|vision)://(?:pair|threads|replies)\?address=https%3A%2F%2F([0-9]{1,3}(?:\.[0-9]{1,3}){3})%3A([1-9][0-9]{3,4})%23[0-9a-f]{64}/#),
      let port = UInt16(match.2), port >= 1024 else { exit(1) }
let ip = match.1.split(separator: ".").compactMap { UInt8($0) }
guard ip.count == 4, ip.map(String.init).joined(separator: ".") == match.1,
      ip[0] == 10 || (ip[0] == 172 && (16...31).contains(ip[1]))
          || (ip[0] == 192 && ip[1] == 168) || (ip[0] == 100 && (64...127).contains(ip[1]))
else { exit(1) }
print(invite, terminator: "")
