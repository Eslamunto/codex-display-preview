import SwiftUI

extension Color {
    static let ink = Color(red: 0.034, green: 0.052, blue: 0.069)
    static let tile = Color(red: 0.085, green: 0.111, blue: 0.136)
    static let sea = Color(red: 0.46, green: 0.95, blue: 0.83)
    static let dim = Color(red: 0.66, green: 0.72, blue: 0.76)
    static let hairline = Color.white.opacity(0.105)
}

struct DisplayMark: View {
    var body: some View {
        Canvas { context, size in
            let d = min(size.width, size.height)
            let frame = CGRect(x: d * 0.07, y: d * 0.07, width: d * 0.86, height: d * 0.86)
            for start in [13.0, 133, 253] {
                var arc = Path()
                arc.addArc(
                    center: CGPoint(x: d / 2, y: d / 2), radius: frame.width / 2, startAngle: .degrees(start),
                    endAngle: .degrees(start + 92), clockwise: false)
                context.stroke(arc, with: .color(.sea), style: StrokeStyle(lineWidth: d * 0.1, lineCap: .round))
            }
            context.fill(Path(ellipseIn: frame.insetBy(dx: d * 0.24, dy: d * 0.24)), with: .color(.sea))
        }.accessibilityHidden(true)
    }
}

struct MainButton: ButtonStyle {
    var light = true
    var destructive = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .frame(maxWidth: .infinity, minHeight: 48)
            .foregroundStyle(destructive ? Color.red : light ? Color.ink : .white)
            .background(light ? Color.sea : .white.opacity(0.09), in: RoundedRectangle(cornerRadius: 16))
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}

struct IconButton: ButtonStyle {
    var active = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 17, weight: .medium))
            .foregroundStyle(active ? Color.ink : .white)
            .frame(width: 44, height: 44)
            .background(active ? Color.sea : Color.white.opacity(0.09), in: Circle())
            .opacity(configuration.isPressed ? 0.55 : 1)
    }
}

extension View {
    func plate() -> some View {
        self.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.tile, in: RoundedRectangle(cornerRadius: 22))
            .overlay(RoundedRectangle(cornerRadius: 22).stroke(Color.hairline, lineWidth: 0.7))
    }
    func smallLabel() -> some View {
        self.font(.system(.caption, design: .monospaced, weight: .semibold)).tracking(1.1)
    }
}

struct DetailSheet<Content: View>: View {
    @Environment(\.dismiss) var dismiss
    let title: String
    @ViewBuilder var content: () -> Content
    var body: some View {
        NavigationStack {
            content().navigationTitle(title).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }.preferredColorScheme(.dark).tint(.sea)
    }
}

struct WarningLine: View {
    let message: String
    var body: some View {
        Label(message, systemImage: "exclamationmark.circle")
            .foregroundStyle(.orange).font(.footnote).fixedSize(horizontal: false, vertical: true)
    }
}
