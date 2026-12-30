import PhotosUI
import SwiftUI

struct ViewfinderPanel: View {
    @ObservedObject var finder: Viewfinder
    @EnvironmentObject var studio: Studio
    @State private var picked: PhotosPickerItem?

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 6) {
                ForEach(LensSource.allCases) { source in
                    let selected = finder.source == source
                    Button {
                        studio.selectCamera(source)
                    } label: {
                        Label(source.rawValue, systemImage: source.symbol)
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 39)
                            .foregroundStyle(selected ? Color.sea : Color.dim)
                            .background(selected ? Color.sea.opacity(0.105) : .clear, in: Capsule())
                    }.accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityIdentifier("source." + source.rawValue)
                }
            }.padding(4).background(.white.opacity(0.05), in: Capsule())

            GeometryReader { geo in
                ZStack {
                    RadialGradient(
                        colors: [
                            Color(red: 0.09, green: 0.24, blue: 0.235), Color(red: 0.049, green: 0.105, blue: 0.132),
                        ], center: .center, startRadius: 1, endRadius: 230)
                    if let shot = finder.snapshot ?? finder.image {
                        Color.black
                        Image(uiImage: shot).resizable().scaledToFit().frame(
                            width: geo.size.width, height: geo.size.height)
                    } else {
                        TargetPattern()
                        VStack(spacing: 11) {
                            if finder.active {
                                ProgressView().tint(.sea)
                                Text(finder.source == .glasses ? studio.glasses.status : "Starting camera…").font(
                                    .footnote)
                            } else {
                                Image(systemName: finder.source == .phone ? "viewfinder" : "eyeglasses")
                                    .font(.system(size: 42, weight: .light)).foregroundStyle(Color.sea)
                                Text(
                                    finder.source == .glasses && !studio.glasses.connected
                                        ? "Connect your glasses" : "What do you see?"
                                )
                                .font(.system(.title3, design: .rounded, weight: .semibold))
                                Text(
                                    finder.source == .phone
                                        ? "Preview first. You choose what to share." : studio.glasses.status
                                )
                                .font(.footnote).foregroundStyle(Color.dim)
                            }
                        }.padding(.horizontal, 24).multilineTextAlignment(.center)
                    }
                    VStack {
                        HStack {
                            HStack(spacing: 7) {
                                Circle().fill(finder.sharing ? Color.red : finder.active ? Color.sea : Color.dim).frame(
                                    width: 7, height: 7)
                                Text(
                                    finder.sharing
                                        ? "SHARING LIVE"
                                        : finder.active
                                            ? "LOCAL PREVIEW" : finder.snapshot != nil ? "SELECTED FRAME" : "CAMERA OFF"
                                )
                                .font(.system(size: 10, weight: .semibold, design: .monospaced)).tracking(0.8)
                            }.padding(.horizontal, 11).padding(.vertical, 8).background(
                                .black.opacity(0.62), in: Capsule())
                            Spacer()
                            if finder.active || finder.snapshot != nil {
                                Button {
                                    finder.stop()
                                } label: {
                                    Image(systemName: "xmark").padding(10).background(
                                        .black.opacity(0.65), in: Circle())
                                }
                                .foregroundStyle(.white).accessibilityLabel(
                                    finder.active ? "Stop camera" : "Remove frame")
                            }
                        }
                        Spacer()
                        if let origin = finder.origin {
                            Text(origin + "  ·  Attached to next request").font(.caption.weight(.semibold)).padding(9)
                                .background(.black.opacity(0.72), in: Capsule())
                        }
                    }.padding(13)
                }
            }.frame(height: finder.active || finder.snapshot != nil ? 295 : 229)
                .clipShape(RoundedRectangle(cornerRadius: 23))
                .overlay(
                    RoundedRectangle(cornerRadius: 23).stroke(finder.sharing ? .red : Color.hairline, lineWidth: 1))
            if let problem = finder.problem { WarningLine(message: problem) }
            HStack(spacing: 10) {
                if finder.snapshot != nil {
                    Button {
                        Task { await studio.readText() }
                    } label: {
                        Label(studio.reading ? "Reading…" : "Read text offline", systemImage: "text.viewfinder")
                    }.buttonStyle(MainButton(light: false)).disabled(studio.reading).accessibilityIdentifier(
                        "readOffline")
                    Button {
                        finder.stop()
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                    }
                    .buttonStyle(IconButton()).accessibilityLabel("Reset frame")
                } else if finder.active {
                    Button {
                        finder.take()
                    } label: {
                        Label("Take frame", systemImage: "camera")
                    }
                    .buttonStyle(MainButton()).disabled(finder.image == nil).opacity(finder.image == nil ? 0.45 : 1)
                    .accessibilityIdentifier("capture")
                    if studio.live.isConnected {
                        Button {
                            if finder.sharing { finder.stop() } else { finder.startSharing() }
                        } label: {
                            Label(
                                finder.sharing ? "Stop video" : "Share live",
                                systemImage: finder.sharing ? "video.slash" : "video")
                        }
                        .buttonStyle(MainButton(light: false, destructive: finder.sharing)).disabled(
                            finder.image == nil)
                    }
                } else {
                    Button {
                        if finder.source == .glasses && !studio.glasses.connected {
                            studio.settings = true
                        } else {
                            Task { await finder.start() }
                        }
                    } label: {
                        Label(
                            finder.source == .glasses && !studio.glasses.connected ? "Set up glasses" : "Open camera",
                            systemImage: "camera")
                    }.buttonStyle(MainButton()).accessibilityIdentifier("camera")
                    PhotosPicker(selection: $picked, matching: .images) { Image(systemName: "photo.on.rectangle") }
                        .buttonStyle(IconButton()).accessibilityLabel("Choose a photo")
                        .onChange(of: picked) { _, item in
                            guard let item else { return }
                            picked = nil
                            Task { await studio.choosePhoto(item) }
                        }
                }
            }
        }
    }
}

private struct TargetPattern: View {
    var body: some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            for r in stride(from: CGFloat(75), through: 220, by: 29) {
                let c = CGRect(x: center.x - r, y: center.y - r, width: 2 * r, height: 2 * r)
                context.stroke(
                    Path(ellipseIn: c), with: .color(.sea.opacity(0.092)),
                    style: StrokeStyle(lineWidth: 0.8, dash: r == 104 ? [2, 6] : []))
            }
            for corner in [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 0), CGPoint(x: 0, y: 1), CGPoint(x: 1, y: 1)] {
                let x = 21 + corner.x * (size.width - 42)
                let y = 21 + corner.y * (size.height - 42)
                var p = Path()
                p.move(to: CGPoint(x: x + (corner.x == 0 ? 13 : -13), y: y))
                p.addLine(to: CGPoint(x: x, y: y))
                p.addLine(to: CGPoint(x: x, y: y + (corner.y == 0 ? 13 : -13)))
                context.stroke(p, with: .color(.sea.opacity(0.42)), lineWidth: 1.25)
            }
        }.accessibilityHidden(true)
    }
}
