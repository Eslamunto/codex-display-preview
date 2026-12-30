// Run on macOS with Swift and FFmpeg (libx265) from the repository root:
// swift scripts/preview-assets.swift .build/generated-assets
// Inspect the two outputs before copying them into display/public and ios/Display/Glasses.
// No camera, network, input media or device data. Bytes can vary by OS and encoder version.
import AppKit
import ImageIO
import UniformTypeIdentifiers

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

guard CommandLine.arguments.count == 2 else {
    fail("Pass an empty output directory.")
}
let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
guard try FileManager.default.contentsOfDirectory(atPath: output.path).isEmpty else {
    fail("Use an empty directory so no files are overwritten.")
}

func canvas(_ width: Int, _ height: Int) -> CGContext {
    CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
}

func writePNG(_ context: CGContext, to url: URL) {
    let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    precondition(CGImageDestinationFinalize(destination))
}

// The eye and terminal prompt follow display/public/lens.svg at twice its view-box size.
// The launcher uses a solid disk and a slightly thinner stroke for the small icon.
let icon = canvas(128, 128)
icon.setFillColor(red: 7 / 255, green: 48 / 255, blue: 69 / 255, alpha: 1)
icon.fillEllipse(in: CGRect(x: 0, y: 0, width: 128, height: 128))
icon.setStrokeColor(red: 128 / 255, green: 235 / 255, blue: 1, alpha: 1)
icon.setLineCap(.round)
icon.setLineJoin(.round)
icon.setLineWidth(9)
icon.move(to: CGPoint(x: 12, y: 64))
icon.addQuadCurve(to: CGPoint(x: 64, y: 102), control: CGPoint(x: 32, y: 102))
icon.addQuadCurve(to: CGPoint(x: 116, y: 64), control: CGPoint(x: 96, y: 102))
icon.addQuadCurve(to: CGPoint(x: 64, y: 26), control: CGPoint(x: 96, y: 26))
icon.addQuadCurve(to: CGPoint(x: 12, y: 64), control: CGPoint(x: 32, y: 26))
icon.closePath()
icon.addLines(between: [CGPoint(x: 44, y: 78), CGPoint(x: 58, y: 64), CGPoint(x: 44, y: 50)])
icon.addLines(between: [CGPoint(x: 68, y: 50), CGPoint(x: 86, y: 50)])
icon.strokePath()
writePNG(icon, to: output.appendingPathComponent("icon.png"))

// The simulator's Sunday list comes from docs/test-cards.html. Keep it distinct
// from the Friday list to catch stale frames in the camera-switching tests.
let card = canvas(720, 1280)
card.setFillColor(red: 0.05, green: 0.16, blue: 0.24, alpha: 1)
card.fill(CGRect(x: 0, y: 0, width: 720, height: 1280))
card.setFillColor(red: 0, green: 1, blue: 1, alpha: 1)
card.fill(CGRect(x: 0, y: 1270, width: 720, height: 10))
let sheet = CGRect(x: 40, y: 390, width: 640, height: 500)
card.setFillColor(gray: 1, alpha: 1)
card.addPath(CGPath(roundedRect: sheet, cornerWidth: 20, cornerHeight: 20, transform: nil))
card.fillPath()

func line(_ text: String, _ size: CGFloat, at baseline: CGFloat, color: NSColor = .black) {
    let label = NSAttributedString(
        string: text, attributes: [.font: NSFont.systemFont(ofSize: size, weight: .semibold), .foregroundColor: color])
    card.textPosition = CGPoint(x: 82, y: 1280 - baseline)
    CTLineDraw(CTLineCreateWithAttributedString(label), card)
}
line("SIMULATED GLASSES", 29, at: 320, color: .white)
line("Pack for Sunday", 56, at: 491)
line("1. Refill the water bottle", 44, at: 597)
line("2. Bring a map", 44, at: 686)
line("3. Pack a rain jacket", 44, at: 775)
line("CAMERA B    /    TEST CARD", 26, at: 990, color: .white)

let frame = output.appendingPathComponent("frame.png")
writePNG(card, to: frame)
defer { try? FileManager.default.removeItem(at: frame) }
let encoder = Process()
encoder.executableURL = URL(fileURLWithPath: "/usr/bin/env")
encoder.arguments = [
    "ffmpeg", "-nostdin", "-n", "-loglevel", "error", "-framerate", "15", "-i", frame.path,
    "-vf", "tpad=stop_mode=clone:stop=119", "-an", "-c:v", "libx265", "-tag:v", "hvc1",
    "-pix_fmt", "yuv420p", "-preset", "fast", "-crf", "21", "-g", "120", "-bf", "0", "-x265-params",
    "pools=2:frame-threads=1:log-level=error",
    output.appendingPathComponent("SimulatedGlasses.mp4").path,
]
try encoder.run()
encoder.waitUntilExit()
guard encoder.terminationStatus == 0 else {
    fail("Could not encode the simulator video. Check that FFmpeg includes libx265.")
}
