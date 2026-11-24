#if os(iOS)
import SwiftUI
import UIKit

final class CinemaAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        guard window?.traitCollection.userInterfaceIdiom != .pad else { return .all }
        return PlaybackOrientation.isPlaying(in: window?.windowScene) ? .allButUpsideDown : .portrait
    }
}

/// Keep phone browsing portrait; only a mounted player opts its scene into rotation.
@MainActor enum PlaybackOrientation {
    private static var players: [String: Set<UUID>] = [:]

    static func isPlaying(in scene: UIWindowScene?) -> Bool {
        guard let scene else { return false }
        return !(players[scene.session.persistentIdentifier] ?? []).isEmpty
    }

    static func register(_ id: UUID, in scene: UIWindowScene) {
        players[scene.session.persistentIdentifier, default: []].insert(id)
        refresh(scene, portrait: false)
    }

    static func unregister(_ id: UUID, in scene: UIWindowScene) {
        players[scene.session.persistentIdentifier]?.remove(id)
        restoreBrowser(in: scene)
    }

    static func restoreBrowser(in scene: UIWindowScene? = nil) {
        let scenes = scene.map { [$0] } ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes where !isPlaying(in: scene) { refresh(scene, portrait: true) }
    }

    private static func refresh(_ scene: UIWindowScene, portrait: Bool) {
        guard scene.traitCollection.userInterfaceIdiom == .phone else { return }
        let apply = {
            for window in scene.windows {
                var controller = window.rootViewController
                controller?.setNeedsUpdateOfSupportedInterfaceOrientations()
                while let presented = controller?.presentedViewController {
                    presented.setNeedsUpdateOfSupportedInterfaceOrientations(); controller = presented
                }
            }
            if portrait, !isPlaying(in: scene) {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { error in
                    PlaybackDiagnostics.shared.record("Orientation", "Portrait restore failed code=\((error as NSError).code)")
                }
            }
        }
        // Rotating the presenting controller while its landscape cover is still dismissing can be
        // rejected by UIKit. Apply the scene geometry after that transition has actually finished.
        if portrait, let transition = activeTransitionCoordinator(in: scene) {
            transition.animate(alongsideTransition: nil) { _ in apply() }
        } else { apply() }
    }

    private static func activeTransitionCoordinator(in scene: UIWindowScene) -> (any UIViewControllerTransitionCoordinator)? {
        var controller = scene.windows.first(where: \.isKeyWindow)?.rootViewController
        while let current = controller {
            if let coordinator = current.transitionCoordinator { return coordinator }
            controller = current.presentedViewController
        }
        return nil
    }
}

struct PlayerOrientationScope: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) { }
    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) { controller.finish() }

    final class Controller: UIViewController {
        private let id = UUID()
        private weak var scene: UIWindowScene?
        override func loadView() { view = UIView(); view.isUserInteractionEnabled = false }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard let scene = view.window?.windowScene else { return }
            self.scene = scene; PlaybackOrientation.register(id, in: scene)
        }
        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            // SwiftUI can retain a dismissed cover, so dismantle alone is too late.
            finish()
        }
        func finish() {
            if let scene { PlaybackOrientation.unregister(id, in: scene) }
            scene = nil
        }
    }
}
#endif
