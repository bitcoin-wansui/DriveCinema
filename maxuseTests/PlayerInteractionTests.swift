import XCTest
import SwiftUI
import SwiftData
@testable import maxuse

@MainActor final class PlayerInteractionTests: XCTestCase {
    func testActualPlayerCanHideReappearAndDismissWithoutBlocking() async throws {
        let container = try ModelContainer(for: LibraryRoot.self, IndexedFile.self, MediaItem.self,
                                          configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "probe-tail", withExtension: "mp4"))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        var closed = false
        let host = UIHostingController(rootView: PlayerPresentationFixture(url: fixture, onClose: { closed = true })
            .environmentObject(AppModel()).modelContainer(container))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(nanoseconds: 800_000_000)
        let presented = try XCTUnwrap(host.presentedViewController)
        let surface = try XCTUnwrap(descendants(presented.view).compactMap { $0 as? PlayerInteractionControl }.first)
        let blank = surface.convert(CGPoint(x: surface.bounds.midX, y: surface.bounds.height * 0.3), to: window)
        XCTAssertTrue(window.hitTest(blank, with: nil) === surface)
        surface.sendActions(for: .touchUpInside)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(window.hitTest(blank, with: nil) === surface)
        surface.sendActions(for: .touchUpInside)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(window.hitTest(blank, with: nil) === surface)
        surface.onBack()
        let deadline = Date().addingTimeInterval(3)
        while !closed && Date() < deadline { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertTrue(closed, "The real player must dismiss without joining VLC workers on the main thread")
        XCTAssertNil(host.presentedViewController)
    }
    func testBlankAreaPassesTouchesToInteractionSurfaceWithControlsShownAndHidden() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        var taps = 0
        var exits = 0
        let host = UIHostingController(rootView: InteractionFixture(onTap: { taps += 1 }, onBack: { exits += 1 }))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(nanoseconds: 200_000_000)
        let surface = try XCTUnwrap(descendants(host.view).compactMap { $0 as? PlayerInteractionControl }.first)
        let blank = surface.convert(CGPoint(x: surface.bounds.midX, y: surface.bounds.height * 0.3), to: window)
        // The shown HUD includes a full-size gradient and spacers. Those must not swallow taps.
        XCTAssertTrue(window.hitTest(blank, with: nil) === surface)
        surface.sendActions(for: .touchUpInside)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(taps, 1)
        XCTAssertTrue(window.hitTest(blank, with: nil) === surface)
        // Show the controls again, as a second real touch-up would do.
        XCTAssertTrue(surface.accessibilityActivate())
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(taps, 2)
        XCTAssertTrue(window.hitTest(blank, with: nil) === surface)
        XCTAssertTrue(surface.gestureRecognizers?.contains { ($0 as? UIScreenEdgePanGestureRecognizer)?.edges == .left } == true)
        surface.onBack()
        XCTAssertEqual(exits, 1)
    }

    func testClosingBeforePeriodicSavePersistsFinalPlaybackPosition() async throws {
        let container = try DemoLibrary.container()
        let file = try XCTUnwrap(container.mainContext.fetch(FetchDescriptor<IndexedFile>()).first)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        var closed = false
        let host = UIHostingController(rootView: HistoryPlayerFixture(file: file, onClose: { closed = true })
            .environmentObject(AppModel(demo: true)).modelContainer(container))
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true }
        // Close before the five-second periodic progress save can hide a lost final save.
        try await Task.sleep(nanoseconds: 2_500_000_000)
        let presented = try XCTUnwrap(host.presentedViewController)
        let surface = try XCTUnwrap(descendants(presented.view).compactMap { $0 as? PlayerInteractionControl }.first)
        surface.onBack()
        let deadline = Date().addingTimeInterval(2)
        while !closed && Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertTrue(closed)
        XCTAssertGreaterThan(file.position, 0.5, "Closing must save the final position before detaching the callback")
    }

    func testPlaybackSpeedButtonAndLongPressDuringActivePlayback() async throws {
        let container = try ModelContainer(for: LibraryRoot.self, IndexedFile.self, MediaItem.self,
                                          configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "probe-tail", withExtension: "mp4"))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let probe = PlayerInteractionProbe()
        var closed = false
        let host = UIHostingController(rootView: PlayerPresentationFixture(url: fixture, probe: probe, onClose: { closed = true })
            .environmentObject(AppModel()).modelContainer(container))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        let playDeadline = Date().addingTimeInterval(5)
        while (probe.engine?.state != .playing || host.presentedViewController == nil || host.presentedViewController?.isBeingPresented == true) && Date() < playDeadline {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let engine = try XCTUnwrap(probe.engine)
        XCTAssertEqual(engine.state, .playing)
        XCTAssertEqual(engine.rate, 1)

        let presented = try XCTUnwrap(host.presentedViewController)
        let surface = try XCTUnwrap(descendants(presented.view).compactMap { $0 as? PlayerInteractionControl }.first)

        // Blank area hits PlayerInteractionControl, while the speed button pill in the bottom bar hits SwiftUI.
        let blankPoint = surface.convert(CGPoint(x: surface.bounds.midX, y: surface.bounds.height * 0.3), to: window)
        let isLandscape = presented.view.bounds.width > presented.view.bounds.height
        let speedButtonPoint = presented.view.convert(CGPoint(
            x: presented.view.safeAreaInsets.left + (isLandscape ? 54 : 46),
            y: presented.view.bounds.height - presented.view.safeAreaInsets.bottom - (isLandscape ? 47 : 39)
        ), to: window)
        XCTAssertTrue(window.hitTest(blankPoint, with: nil) === surface)
        XCTAssertTrue(window.hitTest(speedButtonPoint, with: nil) !== surface, "Speed button must receive its own touches instead of falling through to the blank interaction surface")

        // Opening the speed selector while playing keeps controls visible and changes playback rate.
        probe.toggleSpeedMenu?()
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(probe.isSpeedMenuVisible?(), true)
        XCTAssertEqual(probe.areControlsVisible?(), true)
        probe.selectRate?(1.5)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(probe.isSpeedMenuVisible?(), false)
        XCTAssertEqual(engine.rate, 1.5, accuracy: 0.01)
        XCTAssertEqual(engine.probeRate, 1.5, accuracy: 0.05)

        // Long-pressing blank area during playback holds 2x speed, suppresses tap-to-hide, and restores 1.5x on release.
        surface.beginLongPress()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(probe.isSpeedHoldActive?(), true)
        XCTAssertEqual(engine.rate, 2.0, accuracy: 0.01)
        XCTAssertEqual(engine.probeRate, 2.0, accuracy: 0.05)

        surface.sendActions(for: .touchUpInside)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(probe.areControlsVisible?(), true, "Releasing a long press must not toggle HUD visibility")

        surface.endLongPress()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(probe.isSpeedHoldActive?(), false)
        XCTAssertEqual(engine.rate, 1.5, accuracy: 0.01)
        XCTAssertEqual(engine.probeRate, 1.5, accuracy: 0.05)

        surface.onBack()
        let closeDeadline = Date().addingTimeInterval(3)
        while !closed && Date() < closeDeadline { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertTrue(closed)
    }

    func testContentViewPlayerUsesHorizontalPresentationAndInteractiveEdgeSwipe() async throws {
        let container = try DemoLibrary.container()
        let file = try XCTUnwrap(container.mainContext.fetch(FetchDescriptor<IndexedFile>()).first)
        let app = AppModel(demo: true)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let host = UIHostingController(rootView: ContentView().environmentObject(app).modelContainer(container)
            .defaultAppStorage(try XCTUnwrap(app.demoServices).defaults))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(nanoseconds: 300_000_000)

        app.playingFile = file
        let presentDeadline = Date().addingTimeInterval(3)
        while (host.presentedViewController == nil || host.presentedViewController?.isBeingPresented == true) && Date() < presentDeadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let presented = try XCTUnwrap(host.presentedViewController)
        XCTAssertEqual(presented.modalPresentationStyle, .overFullScreen)
        let delegate = try XCTUnwrap(presented.transitioningDelegate as? HorizontalSwipeTransitionController)
        let presentAnimator = try XCTUnwrap(delegate.animationController(forPresented: presented, presenting: host, source: host) as? HorizontalSlideAnimator)
        XCTAssertTrue(presentAnimator.isPresenting)
        let dismissAnimator = try XCTUnwrap(delegate.animationController(forDismissed: presented) as? HorizontalSlideAnimator)
        XCTAssertFalse(dismissAnimator.isPresenting)

        try await Task.sleep(nanoseconds: 800_000_000)
        let surface = try XCTUnwrap(descendants(presented.view).compactMap { $0 as? PlayerInteractionControl }.first)

        // Cancelling a partial left-edge swipe keeps the player open.
        surface.handleEdgeBack(state: .began, translationX: 0, velocityX: 0)
        surface.handleEdgeBack(state: .changed, translationX: 48, velocityX: 60)
        surface.handleEdgeBack(state: .ended, translationX: 48, velocityX: 60)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertTrue(host.presentedViewController === presented)
        XCTAssertNotNil(app.playingFile)

        // Completing a left-edge swipe dismisses horizontally and clears app.playingFile.
        surface.handleEdgeBack(state: .began, translationX: 0, velocityX: 0)
        surface.handleEdgeBack(state: .changed, translationX: 200, velocityX: 400)
        surface.handleEdgeBack(state: .ended, translationX: 200, velocityX: 650)
        let dismissDeadline = Date().addingTimeInterval(3)
        while (host.presentedViewController != nil || app.playingFile != nil) && Date() < dismissDeadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertNil(host.presentedViewController)
        XCTAssertNil(app.playingFile)
    }

    func testSwipeBackSavesProgressOnlyOnceThePlayerHasGone() async throws {
        let container = try DemoLibrary.container()
        let file = try XCTUnwrap(container.mainContext.fetch(FetchDescriptor<IndexedFile>()).first { !$0.isSubtitle })
        let app = AppModel(demo: true)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let host = UIHostingController(rootView: ContentView().environmentObject(app).modelContainer(container)
            .defaultAppStorage(try XCTUnwrap(app.demoServices).defaults))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(nanoseconds: 300_000_000)
        app.playingFile = file
        let presentDeadline = Date().addingTimeInterval(3)
        while (host.presentedViewController == nil || host.presentedViewController?.isBeingPresented == true) && Date() < presentDeadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let presented = try XCTUnwrap(host.presentedViewController)
        // Long enough to play, short of the periodic progress save.
        try await Task.sleep(nanoseconds: 2_000_000_000)
        let surface = try XCTUnwrap(descendants(presented.view).compactMap { $0 as? PlayerInteractionControl }.first)
        surface.handleEdgeBack(state: .began, translationX: 0, velocityX: 0)
        surface.handleEdgeBack(state: .changed, translationX: 160, velocityX: 900)
        let saved = file.stateUpdatedAt
        surface.handleEdgeBack(state: .ended, translationX: 160, velocityX: 900)
        // Saving as the finger lifts redraws the library underneath while it slides into view.
        XCTAssertEqual(file.stateUpdatedAt, saved)
        let deadline = Date().addingTimeInterval(3)
        while (host.presentedViewController != nil || file.stateUpdatedAt == saved) && Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertNil(host.presentedViewController)
        XCTAssertNotEqual(file.stateUpdatedAt, saved, "Progress is saved once the player has disappeared")
        XCTAssertGreaterThan(file.position, 0)
    }

    func testStandardFullScreenCoverPlayerDismissesHorizontally() async throws {
        let container = try ModelContainer(for: LibraryRoot.self, IndexedFile.self, MediaItem.self,
                                          configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "probe-tail", withExtension: "mp4"))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        var closed = false
        let host = UIHostingController(rootView: PlayerPresentationFixture(url: fixture, onClose: { closed = true })
            .environmentObject(AppModel()).modelContainer(container))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(nanoseconds: 600_000_000)
        let presented = try XCTUnwrap(host.presentedViewController)
        let delegate = try XCTUnwrap(presented.transitioningDelegate as? HorizontalSwipeTransitionController)
        let dismissAnimator = try XCTUnwrap(delegate.animationController(forDismissed: presented) as? HorizontalSlideAnimator)
        XCTAssertFalse(dismissAnimator.isPresenting)

        let surface = try XCTUnwrap(descendants(presented.view).compactMap { $0 as? PlayerInteractionControl }.first)
        surface.onBack()
        let deadline = Date().addingTimeInterval(3)
        while !closed && Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertTrue(closed)
        XCTAssertNil(host.presentedViewController)
    }

    func testHorizontalCoverWaitsForDismissingModalBeforePresenting() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let state = HorizontalCoverWaitState()
        let host = UIHostingController(rootView: HorizontalCoverWaitFixture(state: state))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(nanoseconds: 200_000_000)

        let blocker = UIViewController()
        blocker.modalPresentationStyle = .fullScreen
        host.present(blocker, animated: true)
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertTrue(host.presentedViewController === blocker)

        blocker.dismiss(animated: true)
        state.item = HorizontalFixtureItem()

        let deadline = Date().addingTimeInterval(3)
        while (host.presentedViewController == nil || host.presentedViewController === blocker) && Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let presented = try XCTUnwrap(host.presentedViewController)
        XCTAssertFalse(presented === blocker)
        XCTAssertTrue(presented.transitioningDelegate is HorizontalSwipeTransitionController)
    }

    func testHorizontalFullScreenCoverDismissesViaEnvironmentDismissAndIgnoresSwipeOverChildModal() async throws {
        let container = try DemoLibrary.container()
        let file = try XCTUnwrap(container.mainContext.fetch(FetchDescriptor<IndexedFile>()).first)
        let app = AppModel(demo: true)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let host = UIHostingController(rootView: ContentView().environmentObject(app).modelContainer(container)
            .defaultAppStorage(try XCTUnwrap(app.demoServices).defaults))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(nanoseconds: 300_000_000)

        app.playingFile = file
        let presentDeadline = Date().addingTimeInterval(3)
        while (host.presentedViewController == nil || host.presentedViewController?.isBeingPresented == true) && Date() < presentDeadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let presented = try XCTUnwrap(host.presentedViewController)
        let surface = try XCTUnwrap(descendants(presented.view).compactMap { $0 as? PlayerInteractionControl }.first)

        // An open child modal (like castingSheet on iPad) must block edge-swipe dismissal of PlayerView.
        let childSheet = UIViewController()
        presented.present(childSheet, animated: false)
        surface.handleEdgeBack(state: .began, translationX: 0, velocityX: 0)
        surface.handleEdgeBack(state: .changed, translationX: 200, velocityX: 400)
        surface.handleEdgeBack(state: .ended, translationX: 200, velocityX: 650)
        XCTAssertFalse(presented.isBeingDismissed)
        XCTAssertTrue(host.presentedViewController === presented)
        presented.dismiss(animated: false)

        // Calling onBack() exercises @Environment(\.dismiss) inside HorizontalCoverHostingController.
        surface.onBack()
        let dismissDeadline = Date().addingTimeInterval(3)
        while (host.presentedViewController != nil || app.playingFile != nil) && Date() < dismissDeadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertNil(host.presentedViewController)
        XCTAssertNil(app.playingFile)
    }

    func testHorizontalCoverPresentsNewItemRequestedDuringDismissal() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let state = HorizontalCoverWaitState()
        let host = UIHostingController(rootView: HorizontalCoverWaitFixture(state: state))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(nanoseconds: 200_000_000)

        let first = HorizontalFixtureItem()
        state.item = first
        let firstDeadline = Date().addingTimeInterval(3)
        while (host.presentedViewController == nil || host.presentedViewController?.isBeingPresented == true) && Date() < firstDeadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let firstVC = try XCTUnwrap(host.presentedViewController)

        // Case 1: item clears to nil and a replacement item arrives while firstVC is mid-dismissal.
        let second = HorizontalFixtureItem()
        state.item = nil
        let startDismissDeadline = Date().addingTimeInterval(0.25)
        while !firstVC.isBeingDismissed && Date() < startDismissDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(firstVC.isBeingDismissed)
        state.item = second

        let secondDeadline = Date().addingTimeInterval(3)
        while (host.presentedViewController == nil || host.presentedViewController === firstVC || host.presentedViewController?.isBeingPresented == true) && Date() < secondDeadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let secondVC = try XCTUnwrap(host.presentedViewController)
        XCTAssertFalse(secondVC === firstVC)
        XCTAssertEqual(state.item?.id, second.id)

        // Case 2: @Environment(\.dismiss) starts dismissal of secondVC, and a new item arrives mid-dismissal.
        let third = HorizontalFixtureItem()
        secondVC.dismiss(animated: true)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(secondVC.isBeingDismissed)
        state.item = third

        let thirdDeadline = Date().addingTimeInterval(3)
        while (host.presentedViewController == nil || host.presentedViewController === secondVC || host.presentedViewController?.isBeingPresented == true) && Date() < thirdDeadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let thirdVC = try XCTUnwrap(host.presentedViewController)
        XCTAssertFalse(thirdVC === secondVC)
        XCTAssertEqual(state.item?.id, third.id)
    }

    private func descendants(_ view: UIView) -> [UIView] { view.subviews.flatMap { [$0] + descendants($0) } }
}

private struct HorizontalFixtureItem: Identifiable { let id = UUID() }
@MainActor private final class HorizontalCoverWaitState: ObservableObject {
    @Published var item: HorizontalFixtureItem?
}
private struct HorizontalCoverWaitFixture: View {
    @ObservedObject var state: HorizontalCoverWaitState
    var body: some View {
        Color.clear.horizontalFullScreenCover(item: $state.item) { _ in Color.black }
    }
}

private struct PlayerPresentationFixture: View {
    let url: URL
    var probe: PlayerInteractionProbe? = nil
    let onClose: () -> Void
    @State private var presented = true
    var body: some View {
        Color.clear.fullScreenCover(isPresented: $presented, onDismiss: onClose) { PlayerView(localURL: url, probe: probe) }
    }
}

private struct HistoryPlayerFixture: View {
    let file: IndexedFile
    let onClose: () -> Void
    @State private var presented = true
    var body: some View {
        Color.clear.fullScreenCover(isPresented: $presented, onDismiss: onClose) { PlayerView(file: file) }
    }
}

private struct InteractionFixture: View {
    let onTap: () -> Void
    let onBack: () -> Void
    @State private var visible = true
    var body: some View {
        ZStack {
            Color.black.allowsHitTesting(false)
            PlayerInteractionSurface(onTap: { visible.toggle(); onTap() }, onBack: onBack)
            if visible {
                VStack {
                    HStack { Button("退出", action: onBack); Spacer() }
                    Spacer()
                    Button("暂停") { }
                    Spacer()
                    Slider(value: .constant(0.5))
                }.padding(20).background {
                    LinearGradient(colors: [.black, .clear, .black], startPoint: .top, endPoint: .bottom).allowsHitTesting(false)
                }
            }
        }
    }
}
