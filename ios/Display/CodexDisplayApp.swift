import SwiftUI

@main
struct CodexDisplayApp: App {
    @StateObject private var studio = Studio()
    @Environment(\.scenePhase) private var phase
    @State private var shield: UIWindow?
    var body: some Scene {
        WindowGroup {
            HomeView(studio: studio)
                .preferredColorScheme(.dark)
                .tint(.sea)
                .environmentObject(studio)
                .task {
                    await studio.boot()
                    await studio.desk.watchConnection()
                }
                .onOpenURL { url in Task { await studio.open(url) } }
                .onChange(of: phase) { _, next in
                    coverPrivateViews(next != .active)
                    if next == .background { studio.goPrivate() }
                    if next == .active { Task { await studio.resume() } }
                }
        }
    }

    /// A view overlay inside HomeView sits beneath modals. Cover the whole
    /// scene, including the file review and credentials, for app snapshots.
    @MainActor private func coverPrivateViews(_ covered: Bool) {
        guard covered else {
            shield?.isHidden = true
            shield = nil
            return
        }
        guard shield == nil,
            let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.windows.contains(where: \.isKeyWindow) })
        else { return }
        let cover = UIWindow(windowScene: scene)
        cover.windowLevel = .alert + 1
        cover.isUserInteractionEnabled = false
        cover.rootViewController = UIHostingController(
            rootView: Color.ink.ignoresSafeArea().overlay { DisplayMark().frame(width: 64, height: 64) })
        cover.isHidden = false
        shield = cover
    }
}
