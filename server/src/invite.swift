import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

// Receive only the public address invite on stdin. Each terminal character
// represents a pair of vertically adjacent QR modules.
guard let invite = readLine(), invite.utf8.count <= 160,
      invite.prefixMatch(of: #/codex(?:display|vision)://(?:pair|replies|threads)\?address=/#) != nil
else { exit(1) }
let filter = CIFilter.qrCodeGenerator()
filter.message = Data(invite.utf8)
filter.correctionLevel = "L"
guard let image = filter.outputImage else { exit(1) }
let side = Int(image.extent.width)
var pixels = [UInt8](repeating: 255, count: side * side)
let context = CIContext(options: [.useSoftwareRenderer: true])
context.render(image, toBitmap: &pixels, rowBytes: side, bounds: image.extent,
               format: .L8, colorSpace: CGColorSpaceCreateDeviceGray())
guard pixels.contains(where: { $0 < 128 }) else { exit(1) }

func dark(_ x: Int, _ y: Int) -> Bool {
    guard x >= 0, x < side, y >= 0, y < side else { return false }
    return pixels[y * side + x] < 128
}

// Add a minimum four-module quiet zone, including on dark terminals.
let blocks = [" ", "▀", "▄", "█"]
for y in stride(from: -4, to: side + 4, by: 2) {
    var line = ""
    for x in -4..<(side + 4) {
        line += blocks[(dark(x, y) ? 1 : 0) + (dark(x, y + 1) ? 2 : 0)]
    }
    print(line)
}
